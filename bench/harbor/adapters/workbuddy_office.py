from bench.harbor.adapters import _workbuddy as wb

SUBSET = "office"
JUDGE = wb.judge(SUBSET)
VERIFIER = wb.verifier(SUBSET)
VERIFIER_ENV = wb.VERIFIER_ENV.get(SUBSET, {})
TIMEOUT_MULTIPLIER = wb.TIMEOUT_MULTIPLIER


def prepare(dest, ctx):
    return wb.prepare(SUBSET, dest, ctx)


def check(ctx):
    return wb.check(SUBSET, ctx)
