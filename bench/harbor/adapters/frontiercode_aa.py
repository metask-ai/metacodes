from bench.harbor import suites


def prepare(dest, ctx):
    dataset = ctx.dataset_dir(suites.get("frontiercode-aa-2.0"))
    if not suites.local_tasks(dataset):
        raise ValueError("FrontierCode-AA 2.0 需先配置已授权的 Harbor 题库与验证器目录")
    return dataset
