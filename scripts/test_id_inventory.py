from __future__ import annotations

import argparse
from collections import Counter
from pathlib import Path
import re
import shlex
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ci_scope  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
SOURCES = 'tests/test_ids/linux-sources.tsv'
SCRIPT_SUITES = 'py-scripts-tests'
STEP_RUN = re.compile(r'^(?:      - |        )run: ?(.*)$')
ZIG_VALUE_FLAGS = {'-p', '--prefix', '--test-timeout', '--summary', '--build-file', '--cache-dir', '--global-cache-dir',
                   '--zig-lib-dir', '--search-prefix', '--sysroot', '--libc', '--maxrss', '--seed'}


class InventoryError(Exception):
    pass


def step_script(step):
    for at, line in enumerate(step):
        match = STEP_RUN.match(line)
        if match:
            if not match.group(1).startswith('|'):
                return match.group(1)
            return '\n'.join(body[10:] for body in step[at + 1:] if body.startswith('          '))
    return ''


def full_scope_env(header, row):
    outputs = ci_scope.scope_outputs('full', ci_scope.select('full'))
    env = {name: ci_scope.scope_env_value(tokens, lambda key: row.get(key, False if key in ci_scope.GATE_LEGS else None), outputs)
           for name, tokens in ci_scope.scope_env(header)}
    env['FAST_PATH'] = 'false'
    return env


def leg_commands(workflow, leg):
    jobs = ci_scope.workflow_jobs(workflow)
    found = ci_scope.job_steps(jobs[ci_scope.TEST_ID_JOB]) if jobs and ci_scope.TEST_ID_JOB in jobs else None
    if found is None:
        raise InventoryError(f'cannot read the {ci_scope.TEST_ID_JOB} steps of {ci_scope.CI_WORKFLOW_PATH}')
    header, steps = found
    row = next((dict(row) for row in ci_scope.matrix_rows(header) if dict(row).get('leg') == leg), None)
    if row is None:
        raise InventoryError(f'{ci_scope.TEST_ID_JOB} has no {leg} leg')
    env = full_scope_env(header, row)
    recorded = next((at for at, step in enumerate(steps) if any(ci_scope.TEST_ID_RECORD in line for line in step)), None)
    if recorded is None:
        raise InventoryError(f'{ci_scope.TEST_ID_JOB} no longer records test IDs')
    for step in steps[recorded + 1:]:
        lines = [line for line in re.split(r'\n|&&|\|\||;|\|', step_script(step)) if 'zig build' in line or 'unittest' in line]
        if not lines:
            continue
        tokens = ci_scope.step_condition(step)
        runs = True if tokens is None else ci_scope.condition_value(
            tokens, lambda key: row.get(key, False if key in ci_scope.GATE_LEGS else None),
            lambda name: env.get(name, ''), lambda name: 'Linux' if name == 'os' else None)
        if runs is None:
            raise InventoryError(f'cannot tell whether the {leg} leg runs "{ci_scope.step_name(step)}" on a full run')
        if runs:
            for line in lines:
                yield ci_scope.step_name(step), shlex.split(line)


def script_suite_runs(workflow, leg, runs_by_step):
    runs = []
    for name, words in leg_commands(workflow, leg):
        if words[:3] in (['python3', '-m', 'unittest'], ['python', '-m', 'unittest']):
            runs += [f'{name}: {word}' for word in words[3:] if word.startswith('scripts.tests.')][:1]
        elif words[:2] == ['zig', 'build']:
            invocation, skip = set(), False
            for word in words[2:]:
                if skip or word.startswith('-'):
                    skip = not skip and word in ZIG_VALUE_FLAGS
                    continue
                invocation |= runs_by_step.get(word, set())
            runs += [f'{name}: {module}' for _, module in sorted(invocation)]
    return runs


def inventory(args):
    runs_by_step = {}
    for line in args.script_suite_runs.read_text(encoding='utf-8').splitlines():
        step, index, module = line.split('\t')
        runs_by_step.setdefault(step, set()).add((int(index), module))
    workflow = (ROOT / ci_scope.CI_WORKFLOW_PATH).read_text(encoding='utf-8')
    listed = Counter()
    for line in (ROOT / SOURCES).read_text(encoding='utf-8').splitlines():
        leg, source, root, count = line.split('\t')
        listed['checks' if leg == 'pr-checks' else leg, source, root] += int(count)
    wrong = []
    for leg in ci_scope.TEST_ID_LEGS:
        runs = script_suite_runs(workflow, leg, runs_by_step)
        if listed[leg, SCRIPT_SUITES, '.'] != len(runs):
            wrong.append(f'{leg}\t{SCRIPT_SUITES}\t.\t{len(runs)}  (listed {listed[leg, SCRIPT_SUITES, "."]})\n    '
                         + '\n    '.join(runs))
    if wrong:
        sys.stderr.write(f'{SOURCES}: the {SCRIPT_SUITES} records each Linux CI leg writes on a full run differ from the '
                         'list; Test IDs (Linux) would fail. Set these counts:\n' + '\n'.join(wrong) + '\n')
        return 1
    return 0


def main():
    parser = argparse.ArgumentParser(description=f'Check the {SCRIPT_SUITES} counts in {SOURCES} against the '
                                                 'unittest runs each Linux CI leg makes on a full run.')
    parser.add_argument('--script-suite-runs', required=True, type=Path,
                        help='zig build test-ids:inventory writes it: top-level step, run index, first module')
    try:
        return inventory(parser.parse_args())
    except InventoryError as error:
        sys.stderr.write(f'{error}\n')
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
