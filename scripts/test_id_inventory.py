from __future__ import annotations

import argparse
from collections import Counter
from pathlib import Path
import re
import shlex
import sys

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ci_scope  # noqa: E402
import test_id_baseline as baseline  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = '.github/workflows/ci.yml'
SCRIPT_SUITES = 'py-scripts-tests'
ZIG_VALUE_FLAGS = {'-p', '--prefix', '--test-timeout', '--summary', '--build-file', '--cache-dir', '--global-cache-dir',
                   '--zig-lib-dir', '--search-prefix', '--sysroot', '--libc', '--maxrss', '--seed'}


def condition_tokens(condition):
    tokens = re.findall(r"'[^']*'|&&|\|\||==|!=|!|\(|\)|[\w.-]+", condition)
    baseline.require(''.join(tokens) == re.sub(r'\s+', '', condition), f'unparsed step condition: {condition}')
    return tokens


def evaluate(condition, lookup):
    tokens = condition_tokens(str(condition))
    position = 0

    def take(*expected):
        nonlocal position
        if position < len(tokens) and tokens[position] in expected:
            position += 1
            return tokens[position - 1]
        return None

    def atom():
        nonlocal position
        if take('('):
            value = either()
            baseline.require(take(')'), f'unbalanced step condition: {condition}')
            return value
        baseline.require(position < len(tokens), f'truncated step condition: {condition}')
        token = tokens[position]
        position += 1
        if token.startswith("'"):
            return token[1:-1]
        if take('('):
            baseline.require(take(')') and token in ('always', 'success', 'cancelled', 'failure'),
                    f'unsupported function in step condition: {condition}')
            return token in ('always', 'success')
        return lookup(token)

    def comparison():
        left = atom()
        operator = take('==', '!=')
        if not operator:
            return left
        right = atom()
        return (str(left).lower() == str(right).lower()) == (operator == '==')

    def negation():
        return not negation() if take('!') else comparison()

    def both():
        value = negation()
        while take('&&'):
            value = negation() and value
        return value

    def either():
        value = both()
        while take('||'):
            value = both() or value
        return value

    result = either()
    baseline.require(position == len(tokens), f'unparsed step condition: {condition}')
    return bool(result) and result != 'false'


def full_scope_env(workflow, job):
    outputs = ci_scope.scope_outputs('full', ci_scope.suite_selection('full', (), None, (), None, None, None, None))
    env = {}
    for name, value in {**workflow.get('env', {}), **job.get('env', {})}.items():
        expression = re.fullmatch(r'\$\{\{\s*(.*?)\s*\}\}', str(value))
        if not expression:
            env[name] = str(value)
        elif expression.group(1).startswith('needs.scope.outputs.'):
            env[name] = outputs[expression.group(1).rpartition('.')[2]]
        else:
            env[name] = 'false' if expression.group(1) == 'needs.release-fast-path.outputs.fast' else ''
    return env


def leg_commands(workflow, leg):
    job = workflow['jobs']['gates-linux']
    matrix = next(row for row in job['strategy']['matrix']['include'] if row['leg'] == leg)
    env = full_scope_env(workflow, job)

    def lookup(name):
        scope, _, key = name.partition('.')
        if scope == 'matrix':
            return matrix.get(key, '')
        if scope == 'env':
            return env.get(key, '')
        if name == 'runner.os':
            return 'Linux'
        baseline.require(scope == 'steps' and key.endswith('.outcome'), f'unsupported name in step condition: {name}')
        return 'success'

    steps = job['steps']
    first = next(i for i, step in enumerate(steps) if step.get('name') == 'Record the executed test IDs')
    for step in steps[first + 1:]:
        if 'run' in step and evaluate(step.get('if', 'success()'), lookup):
            for line in re.split(r'\n|&&|\|\||;|\|', step['run']):
                if 'zig build' in line or 'unittest' in line:
                    yield step['name'], shlex.split(line)


def script_suite_runs(workflow, leg, runs_by_step):
    runs = []
    for name, words in leg_commands(workflow, leg):
        if words[:3] in (['python3', '-m', 'unittest'], ['python', '-m', 'unittest']):
            if any(word.startswith('scripts.tests.') for word in words[3:]):
                runs.append(f'{name}: {shlex.join(words)}')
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
    for line in args.script_suite_runs.read_text().splitlines():
        step, index, module = line.split('\t')
        runs_by_step.setdefault(step, set()).add((int(index), module))
    workflow = yaml.safe_load((ROOT / WORKFLOW).read_text(encoding='utf-8'))
    listed = Counter()
    for line in (ROOT / baseline.SOURCES).read_text(encoding='utf-8').splitlines():
        leg, source, root, count = line.split('\t')
        listed['checks' if leg == 'pr-checks' else leg, source, root] += int(count)
    wrong = []
    for leg in baseline.LEGS:
        runs = script_suite_runs(workflow, leg, runs_by_step)
        if listed[leg, SCRIPT_SUITES, '.'] != len(runs):
            wrong.append(f'{leg}\t{SCRIPT_SUITES}\t.\t{len(runs)}  (listed {listed[leg, SCRIPT_SUITES, "."]})\n    '
                         + '\n    '.join(runs))
    if wrong:
        sys.stderr.write(f'{baseline.SOURCES}: the {SCRIPT_SUITES} records each Linux CI leg writes on a full run differ from the '
                         f'list; Test IDs (Linux) would fail. Set these counts:\n' + '\n'.join(wrong) + '\n')
        return 1
    return 0


def main():
    parser = argparse.ArgumentParser(description=f'Check the {SCRIPT_SUITES} counts in {baseline.SOURCES} against the '
                                                 'unittest runs each Linux CI leg makes on a full run.')
    parser.add_argument('--script-suite-runs', required=True, type=Path,
                        help='zig build test-ids:inventory writes it: top-level step, run index, first module')
    return inventory(parser.parse_args())


if __name__ == '__main__':
    raise SystemExit(main())
