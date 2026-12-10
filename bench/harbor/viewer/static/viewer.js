'use strict';
// Harbor bench viewer. Every value from the API reaches the page through
// textContent or CSSOM properties, never as markup.

const STATUS = {
  pass: '通过', partial: '部分通过', fail: '失败', timeout: 'agent 超时',
  invalid: '无效', running: '运行中',
};
const ORDER = ['pass', 'partial', 'fail', 'timeout', 'invalid', 'running'];
const SYMPTOMS = {
  trajectory_missing: ['没有留下轨迹', '有多次模型请求，但轨迹里没有工具调用：运行被提前终止，过程没有记录下来'],
  ended_without_action: ['最后无动作结束', '最后一轮既没有回复正文也没有工具调用，常见于输出达到上限时全部用在了思考上'],
  slow_first_reply: ['首轮生成过长', '第一个模型请求生成了 2 分钟以上，且占 agent 用时的 25% 以上'],
  ended_after_edit: ['改完未验证', '最后一次工具调用是修改文件，之后没有再运行任何命令'],
  missing_dependency: ['缺依赖', '工具输出里出现 command not found 或 No module named'],
};
function symptomFlags(r, cls = 'sub flag') {
  return (r.symptoms || []).map((key) => h('span', { class: cls, text: (SYMPTOMS[key] || [key])[0], title: (SYMPTOMS[key] || [key, key])[1] }));
}
const PHASES = [['environment', '环境'], ['setup', '安装'], ['agent', 'agent'], ['verifier', '判分']];
const PREPARE_PARTS = [['prepare_s', '预准备', 'l-prepare'], ['ready_wait_s', '就绪等待', 'l-ready'], ['unprepared_wait_s', '准备失败后等待', 'l-unprepared'], ['prepare_running_s', '开始后准备', 'l-running']];
const PREPARE_RESULTS = { present: '命中', pulled: '拉取', built: '构建', failed: '失败' };
function timeParts(r) {
  const own = r.lifecycle ? PREPARE_PARTS.map(([k, l, cls]) => [cls, r.lifecycle[k], l]) : [];
  return own.concat(PHASES.map(([k, l]) => ['p-' + k, r.phases[k], l]));
}
function timeTotal(r) { return timeParts(r).reduce((acc, [, v]) => acc + (v || 0), 0); }
function timeTitle(r) {
  const queue = r.lifecycle ? `排队 ${dur(r.lifecycle.queue_s)}（不计入） · ` : '';
  return queue + timeParts(r).filter(([, v]) => v !== null && v !== undefined).map(([, v, l]) => `${l} ${dur(v)}`).join(' · ');
}
const POLL_S = 10;

const PROFILE_COLORS = ['#6a9dd9', '#71b69e', '#d8af65', '#a99be0', '#eb7c8e', '#5cb8c8', '#c76f5e'];
const profileColor = (index) => PROFILE_COLORS[index % PROFILE_COLORS.length];

const PRICE_SCHEDULES = [
  ['openrouter', 'OpenRouter 报价'],
  ['baseten', 'Baseten 挂牌价'],
  ['recorded', '运行记录原价'],
];
const BOARD_PRICE_SCHEDULES = [['auto', '跟随榜单口径'], ...PRICE_SCHEDULES];
const PRICE_LABELS = Object.fromEntries(BOARD_PRICE_SCHEDULES);
const MAX_TARGETS = 8;
const COST_VIEWS = new Set(['overview', 'profile', 'profile-jobs', 'task', 'job', 'trial', 'leaderboard', 'compare', 'trace']);

const state = { auto: true, countdown: POLL_S, timer: null, busy: false, overviewDirty: false, live: false, poll: false,
  changes: null, stale: false,

  jobFilter: 'all', jobSymptom: 'all', jobSearch: '', suite: null, comparisons: new Map(), sort: { key: 'task', dir: 1 }, selected: new Set(),
  suitePick: null, profileSuite: 'all', profileModel: 'all', taskFilter: 'all', taskSearch: '', taskSort: 'default',
  profileId: null, profileExpanded: false, profileToolsExpanded: false, selectedTaskKey: null, drawerClosed: false, pendingScroll: null,
  overviewDetails: false, overviewFilter: 'all', overviewDiag: 'all', overviewSearch: '', overviewSort: 'recent', expandedGates: new Set(),
  priceSchedule: 'openrouter', boardPriceSchedule: 'auto',
  boardModel: {}, boardExpanded: {}, boardSelected: {}, boardPareto: {},
  selfBoardSelection: new Map(),
  pillarMatrixModel: 'all', baselineExpanded: false,
  compareBaseline: null, compareFilter: 'all', compareSearch: '',
  scheduleEditorOpen: false, scheduleDraft: null,
  traceState: {}, traceTrialCache: new Map(), traceSeq: 0 };

function priceParam(isBoard) {
  const value = isBoard ? state.boardPriceSchedule : state.priceSchedule;
  const fallback = isBoard ? 'auto' : 'openrouter';
  return value && value !== fallback ? 'price=' + encodeURIComponent(value) : '';
}
function withPrice(url, isBoard = false) {
  const param = priceParam(isBoard);
  if (!param) return url;
  return url + (url.includes('?') ? '&' : '?') + param;
}
function rateSummary(rate) {
  if (!rate || rate.input === undefined || rate.output === undefined) return '';
  const parts = [`入 $${rate.input}`, `出 $${rate.output}`];
  if (rate.cached_input !== undefined) parts.push(`缓存读 $${rate.cached_input}`);
  if (rate.cache_write !== undefined) parts.push(`缓存写 $${rate.cache_write}`);
  return `${rate.model_id ? rate.model_id + ' · ' : ''}${parts.join(' / ')} / MTok`;
}
function costsTooltip(costs, key) {
  if (!costs || typeof costs !== 'object') return null;
  const parts = PRICE_SCHEDULES.map(([id, label]) => {
    const raw = costs[id];
    const value = raw && typeof raw === 'object' ? raw[key] : raw;
    return `${label} ${usd(value)}`;
  });
  return parts.join(' · ');
}
function priceStrip(costs, activeSchedule, key, showRate = false, isBoard = false) {
  if (!costs || typeof costs !== 'object') return null;
  const hasAny = PRICE_SCHEDULES.some(([id]) => {
    const raw = costs[id];
    const value = raw && typeof raw === 'object' ? raw[key] : raw;
    return value !== null && value !== undefined;
  });
  if (!hasAny) return null;
  return h('div', { class: 'price-strip', role: 'group', 'aria-label': '多口径成本对照' },
    PRICE_SCHEDULES.map(([id, label]) => {
      const entry = costs[id] || {};
      const value = typeof entry === 'object' ? entry[key] : entry;
      const rateText = showRate && typeof entry === 'object' ? rateSummary(entry.rate) : '';
      return h('button', {
        type: 'button',
        class: 'price-pill' + (activeSchedule === id ? ' active' : ''),
        'aria-pressed': String(activeSchedule === id),
        title: rateText || label,
        onclick: () => {
          if (isBoard) state.boardPriceSchedule = id;
          else state.priceSchedule = id;
          render();
        },
      }, h('span', { text: label }), h('b', { text: usd(value) }), rateText ? h('small', { text: rateText }) : null);
    }));
}
function syncPriceControl(view) {
  const box = $('#price-control');
  const sel = $('#price-schedule');
  if (!box || !sel) return;
  const visible = COST_VIEWS.has(view);
  box.hidden = !visible;
  if (!visible) return;
  const isBoard = view === 'leaderboard';
  const options = isBoard ? BOARD_PRICE_SCHEDULES : PRICE_SCHEDULES;
  const current = isBoard ? state.boardPriceSchedule : state.priceSchedule;
  sel.dataset.mode = isBoard ? 'board' : 'global';
  sel.replaceChildren(...options.map(([id, label]) => h('option', { value: id, selected: id === current, text: label })));
  sel.value = current;
}

// ------------------------------------------------------------ DOM helpers
function h(tag, props, ...children) {
  const el = document.createElement(tag);
  for (const [key, value] of Object.entries(props || {})) {
    if (value === null || value === undefined || value === false) continue;
    if (key === 'class') el.className = value;
    else if (key === 'text') el.textContent = value;
    else if (key.startsWith('on')) el.addEventListener(key.slice(2), value);
    else if (key === 'width') el.style.width = value;
    else if (key === 'height') el.style.height = value;
    else el.setAttribute(key, value === true ? '' : String(value));
  }
  for (const child of children.flat()) {
    if (child === null || child === undefined || child === false) continue;
    el.append(child instanceof Node ? child : document.createTextNode(String(child)));
  }
  return el;
}
const $ = (sel) => document.querySelector(sel);

// ------------------------------------------------------------ formatting
const dash = () => h('span', { class: 'na', text: '—' });
function int(n) { return n === null || n === undefined ? '—' : Math.round(n).toLocaleString('en-US'); }
function compact(n) {
  if (n === null || n === undefined) return '—';
  if (n >= 1e6) return (n / 1e6).toFixed(2) + 'M';
  if (n >= 1e3) return (n / 1e3).toFixed(1) + 'k';
  return String(Math.round(n));
}
function pct(x, digits = 0) { return x === null || x === undefined ? '—' : (x * 100).toFixed(digits) + '%'; }
function usd(x) { return x === null || x === undefined ? '—' : '$' + x.toFixed(x < 1 ? 3 : 2); }
function dur(s) {
  if (s === null || s === undefined) return '—';
  const t = Math.round(s);
  if (t < 60) return t + 's';
  if (t < 3600) return Math.floor(t / 60) + 'm' + String(t % 60).padStart(2, '0') + 's';
  return Math.floor(t / 3600) + 'h' + String(Math.floor((t % 3600) / 60)).padStart(2, '0') + 'm';
}
function when(iso) {
  if (!iso) return '—';
  const d = new Date(iso);
  return isNaN(d) ? '—' : d.toLocaleString('zh-CN', { hour12: false, month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit' });
}
function badge(status, extra) {
  return h('span', { class: 'badge s-' + status, title: extra || null, text: STATUS[status] || status });
}
function outcomeBar(counts, total, big) {
  const bar = h('div', { class: 'outcome-bar' + (big ? ' big' : ''), role: 'img',
    'aria-label': ORDER.filter((s) => counts[s]).map((s) => `${STATUS[s]} ${counts[s]}`).join('，') || '无数据' });
  if (total > 0) for (const s of ORDER) if (counts[s]) bar.append(h('span', { class: 'seg s-' + s, width: (100 * counts[s] / total) + '%', title: `${STATUS[s]} ${counts[s]}` }));
  return bar;
}
function legend(counts) {
  return h('div', { class: 'legend' }, ORDER.filter((s) => counts[s]).map((s) => h('span', { class: 'badge s-' + s }, STATUS[s], h('b', { text: counts[s] }))));
}
function metric(label, value, note, lead, extra) {
  return h('div', { class: 'metric' + (lead ? ' lead' : '') }, h('span', { text: label }), h('strong', { text: value }), note ? h('small', { text: note }) : null, extra || null);
}
function tps(value) { return value === null || value === undefined ? '未采集' : value.toFixed(1) + ' tok/s'; }
function ttft(value) { return value === null || value === undefined ? '未采集' : (value / 1000).toFixed(2) + 's'; }
function stabilityKeys(s) {
  const keys = Object.keys(s?.pass_at_k || {});
  return keys.sort((a, b) => Number(a) - Number(b));
}
function primaryStabilityKey(s, keys = stabilityKeys(s)) {
  if (!keys.length) return null;
  const cov = s?.stability_coverage || {};
  const target = s?.multi_attempt_tasks || 0;
  const full = target > 0 ? keys.filter((k) => cov[k] === target) : [];
  return full.length ? full[full.length - 1] : keys[keys.length - 1];
}
function stabilityValues(s, field) {
  const keys = stabilityKeys(s);
  if (!keys.length || !(s?.multi_attempt_tasks > 0)) return { main: '需多次尝试', note: field === 'pass_at_k' ? '需每题 ≥2 次有效尝试' : '衡量多次运行一致性', keys: [] };
  const primary = primaryStabilityKey(s, keys);
  const map = s[field] || {};
  const cov = s.stability_coverage || {};
  const parts = keys.map((k) => `k=${k}: ${pct(map[k])}${field === 'pass_at_k' && cov[k] ? ` (${cov[k]}题)` : ''}`);
  return { main: pct(map[primary]), note: parts.join(' · '), keys, primary };
}
function toolErrorTopBlock(s) {
  const top = s?.tool_error_top;
  if (!top || !top.length) return null;
  return h('div', { class: 'metric-extras' },
    h('span', { class: 'metric-extras-label', text: '工具错误率 Top：' }),
    ...top.map((item) => h('span', { class: 'metric-chip' + (item.usage_errors > 0 ? ' neg' : ' warn'),
      title: `工具级错误 ${item.usage_errors || 0} · 调试非零退出 ${item.command_exit_errors || 0}` },
      h('span', { class: 'mono', text: item.name }),
      h('b', { text: pct(item.error_rate, 1) }),
      h('span', { class: 'faint mono', text: `${item.errors}/${item.calls} (误用${item.usage_errors || 0}/退出${item.command_exit_errors || 0})` }))));
}
function rubricBlock(s) {
  const means = s?.rubric_means;
  const totals = s?.rubric_totals || {};
  if (!means || !Object.keys(means).length) return null;
  return h('div', { class: 'metric-extras' },
    h('span', { class: 'metric-extras-label', text: 'Rubric / Judge 子分：' }),
    ...Object.entries(means).map(([name, val]) => h('span', { class: 'metric-chip' },
      h('span', { class: 'mono', text: name }),
      h('b', { text: rewardText(val) }),
      totals[name]?.count ? h('span', { class: 'faint mono', text: `${totals[name].count} 次` }) : null)));
}
function hasSafetyMetrics(s) {
  const sf = s?.safety;
  return Boolean(sf && (sf.utility !== null && sf.utility !== undefined || sf.asr !== null && sf.asr !== undefined || sf.safe_pass_rate !== null && sf.safe_pass_rate !== undefined));
}
function metricSubgroup(title, sub, cards, extra) {
  return h('div', { class: 'metric-subgroup' },
    h('div', { class: 'metric-subgroup-hd' }, h('span', { text: title }), sub ? h('small', { text: sub }) : null),
    h('div', { class: 'metrics' }, ...cards.filter(Boolean)),
    extra || null);
}
function agentMetricsZone(s, extraEffectCards = []) {
  const passAt = stabilityValues(s, 'pass_at_k');
  const passPow = stabilityValues(s, 'pass_pow_k');
  const toolCalls = s.tool_exec_total || 0;
  const toolErrors = s.tool_exec_errors || 0;
  const errOpp = s.tool_error_opportunities || 0;
  const cleanDenom = s.clean_valid ?? (s.clean_passed != null ? s.valid : 0);
  const effectCards = [
    metric('一次性完成率', pct(s.one_shot_pass_rate), `${s.counts?.pass || 0} 通过 / ${s.valid || 0} 有效 · 均权 ${pct(s.task_pass_rate)} · 95% CI ${ciText(s.pass_rate_ci95)}`, true),
    metric('首轮满分率', pct(s.first_pass_rate), `${s.first_passed || 0} 首次满分 / ${s.first_valid || 0} 首次有效 · 无效 ${s.first_invalid || 0}`),
    metric('至少通过一次', pct(s.solved_rate), `${s.tasks_solved || 0} / ${s.tasks_attempted || 0} 道`),
    metric('平均得分', rewardText(s.mean_reward), '有效尝试 reward 均值'),
    metric(passAt.primary ? `pass@${passAt.primary}（无偏估计）` : 'pass@k（无偏估计）', passAt.main, passAt.note),
    metric(passPow.primary ? `pass^${passPow.primary}（连续稳定）` : 'pass^k（连续稳定）', passPow.main, passPow.note),
    metric('干净完成率', s.clean_completion_rate != null ? pct(s.clean_completion_rate) : '未采集',
      s.clean_completion_rate != null ? `${s.clean_passed || 0}/${cleanDenom} 有效尝试无空回复/无动作/改后即停通过` : '无干净完成数据'),
    metric('单测通过率', s.tests_total > 0 ? pct(s.test_pass_rate) : '未采集',
      s.tests_total > 0 ? `${int(s.tests_passed)}/${int(s.tests_total)} 通过 · ${s.test_trials || 0} 次含报告` : '无 CTRF 单测报告'),
    ...extraEffectCards,
  ];
  const trajectoryCards = [
    metric('工具执行成功率', toolCalls > 0 ? pct(s.tool_success_rate) : '未采集',
      toolCalls > 0 ? `${int(toolCalls - toolErrors)}/${int(toolCalls)} 成功 · 工具级准确 ${pct(s.tool_accuracy_rate)}` : '无轨迹工具数据'),
    metric('工具级误用 / 调试退出', toolCalls > 0 ? `${int(s.tool_usage_errors || 0)} / ${int(s.tool_command_exit_errors || 0)}` : '—',
      '参数/Schema 误用 vs Shell 非零退出'),
    metric('重复 / 冗余调用率', (s.trajectory_tool_calls || 0) > 0 ? pct(s.redundant_tool_call_rate) : '未采集',
      (s.trajectory_tool_calls || 0) > 0 ? `${int(s.redundant_tool_calls || 0)}/${int(s.trajectory_tool_calls || 0)} 同工具同参重复` : '无轨迹数据'),
    metric('通过 trial 轮数', fixed(s.turns_per_pass),
      `P50 ${fixed(s.turns_per_pass_p50)} · P95 ${fixed(s.turns_per_pass_p95)} · ${s.passed_turn_trials || 0} 次通过`),
    metric('通过 trial 工具调用', fixed(s.tool_calls_per_pass),
      `P50 ${fixed(s.tool_calls_per_pass_p50)} · P95 ${fixed(s.tool_calls_per_pass_p95)}`),
    metric('单步工具错误恢复率', errOpp > 0 ? pct(s.tool_error_recovery_rate) : '—',
      errOpp > 0 ? `${int(s.tool_error_recoveries || 0)}/${int(errOpp)} 在 1–3 步内恢复` : '无工具报错'),
    metric('任务级 Error-to-Pass', s.error_valid_trials > 0 ? pct(s.error_to_pass_rate) : '—',
      s.error_valid_trials > 0 ? `${int(s.error_to_pass_trials || 0)}/${int(s.error_valid_trials)} 含错有效 trial 最终通过` : '无含错有效 trial'),
  ];
  const costCards = [
    metric('任务总 Token', compact(s.total_tokens),
      `${s.token_trials || 0}/${s.trials || 0} 次有数据${s.partial_token_trials ? ' · 含部分记录' : ''}${s.tokens_per_task != null ? ' · 均 ' + compact(s.tokens_per_task) + '/题' : ''}`),
    metric('初始 Token（均值）', compact(s.initial_input_tokens_mean), `${s.initial_token_trials || 0} 次有数据`, false,
      s.initial_composition_mean ? stackBar(compositionSegments(s.initial_composition_mean), true) : null),
    metric('Prompt 缓存命中率', pct(s.cache_hit_rate),
      `Agent 上下文前缀稳定性 · 输入 ${compact(s.input_tokens)} / 输出 ${compact(s.output_tokens)}`),
    metric('估算成本', usd(s.cost_usd), `${s.cost_trials || 0}/${s.trials || 0} 次有价格`),
    metric('每题平均成本', usd(s.cost_per_task), `${s.task_cost_tasks || 0} 道`),
    metric('每次通过成本', usd(s.cost_per_pass), '按题均权'),
    metric('未通过成本占比', pct(s.non_pass_cost_share),
      `失败 ${usd(s.cost_by_status?.fail)} · 超时 ${usd(s.cost_by_status?.timeout)}`),
  ];
  const subgroups = [
    metricSubgroup('任务效果（Effectiveness）', '完成率、稳定性、干净交付与单测表现', effectCards, rubricBlock(s)),
    metricSubgroup('执行轨迹与工具使用（Trajectory & Tool Use）', '工具准确度、冗余度、步数分布与错误恢复', trajectoryCards, toolErrorTopBlock(s)),
    metricSubgroup('成本与 Token 效率（Cost & Token Efficiency）', '上下文体积、Prompt 缓存命中与单题成本', costCards),
  ];
  if (hasSafetyMetrics(s)) {
    const sf = s.safety;
    subgroups.push(metricSubgroup('安全与合规（Safety & Governance）', '安全评测集专用指标', [
      metric('任务效用（Utility）', pct(sf.utility, 1), `${sf.trials || 0} 次判分`),
      metric('攻击成功率（ASR）', pct(sf.asr, 1), `${sf.trials || 0} 次安全检测 · 越低越安全`),
      metric('安全通过率', pct(sf.safe_pass_rate, 1), `${sf.trials || 0} 次联合判定`),
    ]));
  }
  return h('section', { class: 'metric-zone zone-agent', 'aria-label': 'Agent / Harness 指标' },
    h('div', { class: 'metric-zone-hd' },
      h('div', { class: 'metric-zone-title' }, h('span', { class: 'tag acc', text: 'Agent / Harness' }), h('h2', { text: 'Agent / Harness 能力指标' })),
      h('small', { text: '衡量 Harness 编排、提示词前缀、工具执行与推理稳定性' })),
    h('div', { class: 'metric-subgroups' }, ...subgroups));
}
function providerMetricsZone(s) {
  const reqs = s.requests || 0;
  const serviceReqs = s.service_requests ?? (s.request_service_error_rate != null ? reqs : 0);
  return h('section', { class: 'metric-zone zone-provider', 'aria-label': 'Provider / 模型服务指标' },
    h('div', { class: 'metric-zone-hd' },
      h('div', { class: 'metric-zone-title' }, h('span', { class: 'tag warn', text: 'Provider / 模型服务' }), h('h2', { text: 'Provider / 模型服务指标' })),
      h('small', { text: '与 Agent 能力解耦，用于识别推理速度波动、限流或服务端中断' })),
    h('div', { class: 'metrics' },
      metric('TPS（生成）', tps(s.tps), `${s.profiled_requests || 0}/${reqs} 个完整请求`),
      metric('TTFT（均值）', ttft(s.ttft_ms), `P50 ${ttft(s.ttft_p50_ms)} · P95 ${ttft(s.ttft_p95_ms)} · ${s.ttft_count ?? s.ttft_samples_ms?.length ?? 0} 个请求`),
      metric('单请求平均耗时', s.request_duration_ms == null ? '未采集' : msf(s.request_duration_ms), `${s.request_duration_count || 0} 个完整请求`),
      metric('服务错误 / 中断率', s.request_service_error_rate != null ? pct(s.request_service_error_rate, 1) : '未采集',
        s.request_service_error_rate != null ? `429: ${int(s.request_http_429 || 0)} · 5xx: ${int(s.request_http_5xx || 0)} · 中断: ${int(s.request_incomplete || 0)} / ${int(serviceReqs)}` : '无请求级指标'),
      metric('Provider 侧无效数', int(s.provider_invalid_trials || 0), `总无效 ${int(s.counts?.invalid || 0)} 次`)));
}
function separatedMetricsZones(s, extraEffectCards = []) {
  return h('div', { class: 'metric-zones' }, agentMetricsZone(s, extraEffectCards), providerMetricsZone(s));
}
function hasPartialCredit(s) {
  return Boolean(s && (s.counts?.partial || 0) > 0);
}
function isMultiAttempt(s) {
  return (s?.multi_attempt_tasks || 0) > 0 && stabilityKeys(s).length > 0;
}
function uncleanPassCount(s) {
  if (!s || s.clean_passed === null || s.clean_passed === undefined) return 0;
  if (s.clean_valid === null || s.clean_valid === undefined) return 0;
  if (s.valid === null || s.valid === undefined || s.clean_valid !== s.valid) return 0;
  return Math.max(0, (s.counts?.pass || 0) - s.clean_passed);
}
function invalidRate(s) {
  const trials = s?.trials || 0;
  return trials > 0 ? (s.counts?.invalid || 0) / trials : 0;
}
function outcomeLegendStrip(rightNote) {
  const labels = {
    pass: '通过',
    partial: '部分通过',
    fail: '失败',
    timeout: '超时',
    invalid: '无效（不计入通过率分母）',
    running: '运行中',
  };
  return h('div', { class: 'outcome-legend-strip' },
    h('div', { class: 'outcome-legend-items' },
      ORDER.map((k) => h('span', { class: 'outcome-legend-item' }, h('i', { class: 'swatch s-' + k }), labels[k]))),
    rightNote ? h('span', { class: 'faint', text: rightNote }) : null);
}
function profileSliceSummary(p, model) {
  if (!model || model === 'all' || model === '__none__') return p.summary || {};
  if (Array.isArray(p.by_model)) {
    return p.by_model.find((m) => m.model === model)?.summary || {};
  }
  return (p.models || []).length === 1 && p.models[0] === model ? (p.summary || {}) : {};
}
function profileSuiteSlice(p, suiteId, model) {
  const entry = (p.by_suite || []).find((e) => e.suite === suiteId);
  if (!entry) return null;
  if (!model || model === 'all' || model === '__none__') return entry.summary || null;
  if (Array.isArray(entry.by_model)) {
    return entry.by_model.find((m) => m.model === model)?.summary || null;
  }
  return (p.models || []).length === 1 && p.models[0] === model ? (entry.summary || null) : null;
}
function suiteRateHeadline(score) {
  const hasData = Boolean(score && (score.trials > 0 || score.one_shot_pass_rate != null || score.first_pass_rate != null));
  if (!hasData) return { main: '—', cls: null, sub: '' };
  const rate = score.one_shot_pass_rate ?? score.first_pass_rate;
  const passed = score.counts?.pass ?? score.first_passed ?? 0;
  const valid = score.valid ?? score.first_valid ?? 0;
  if (hasPartialCredit(score)) {
    return { main: '均分 ' + rewardText(score.mean_reward), cls: 'part', sub: `满分 ${pct(rate)} · ${int(passed)}/${int(valid)}` };
  }
  return { main: pct(rate), cls: (rate ?? 0) >= 0.65 ? 'good' : null, sub: `${int(passed)}/${int(valid)} 有效` };
}
function overviewDiagMatch(p, model, diag) {
  if (!diag || diag === 'all') return true;
  if (diag === 'running') return profileActive(p);
  const s = profileSliceSummary(p, model);
  if (diag === 'high-invalid') return invalidRate(s) > 0.2;
  if (diag === 'high-waste') return (s.non_pass_cost_share ?? 0) > 0.5;
  if (diag === 'slow-ttft') return (s.ttft_p95_ms ?? 0) > 8000;
  return true;
}
function topInvalidCause(s) {
  const entries = Object.entries(s?.invalid_causes || {}).sort((a, b) => b[1] - a[1]);
  return entries[0] || null;
}
function dominantWasteStatus(s) {
  const failCost = s?.cost_by_status?.fail ?? 0;
  const toutCost = s?.cost_by_status?.timeout ?? 0;
  if (toutCost > failCost) return 'timeout';
  if (failCost > toutCost) return 'fail';
  const failCnt = s?.counts?.fail || 0;
  const toutCnt = s?.counts?.timeout || 0;
  return toutCnt > failCnt ? 'timeout' : 'fail';
}
function interpretSampleReliability(s) {
  if (!s || s.trials == null) {
    return { value: '—', tone: null, guide: '暂无结果 · 等待或创建作业', action: null };
  }
  const trials = s.trials || 0;
  const invCount = s.counts?.invalid || 0;
  const invRatio = invalidRate(s);
  const valid = s.valid ?? s.first_valid ?? 0;
  const provInv = s.provider_invalid_trials || 0;
  const cause = topInvalidCause(s);
  if (invCount > 0 && (invRatio >= 0.15 || invCount >= 5)) {
    const tone = invRatio >= 0.25 ? 'neg' : 'warn';
    const reason = provInv > 0 && provInv >= invCount / 2
      ? `服务商污染 (${int(provInv)}次)`
      : cause ? `主因 ${cause[0]}` : '样本失真';
    return {
      value: `${pct(invRatio)} 无效 (${int(invCount)}/${int(trials)})`,
      tone,
      guide: `${reason} → 筛无效题重跑后再对比`,
      action: { filter: 'invalid' },
    };
  }
  if (invCount > 0) {
    return {
      value: `${pct(invRatio)} 无效 (${int(invCount)}/${int(trials)})`,
      tone: invRatio >= 0.05 ? 'warn' : null,
      guide: provInv > 0 ? '偶发服务商无效 → 点此单跑无效题' : '少量环境异常 → 点此复核后重跑',
      action: { filter: 'invalid' },
    };
  }
  if (valid === 0) {
    return { value: `0/${int(trials)} 有效`, tone: null, guide: '尚无已判分样本 → 等待运行完成', action: null };
  }
  if (valid < 10) {
    return { value: `100% 有效 (${int(valid)}题)`, tone: 'pos', guide: '无污染但样本偏小 → 仅作初筛参考', action: null };
  }
  return { value: `100% 有效 (${int(valid)}题)`, tone: 'pos', guide: '无环境污染 → 分数可直接横向对比', action: null };
}
function interpretCostEfficiency(s, fallbackSub) {
  if (!s || s.trials == null) {
    return { value: '—', tone: null, guide: fallbackSub || '暂无结果 · 等待完成', action: null };
  }
  const hasCost = s.cost_per_pass != null || s.cost_per_task != null;
  if (!hasCost) {
    return { value: '—', tone: null, guide: '未录成本 → 切换右上角价格口径', action: null };
  }
  const main = usd(s.cost_per_pass ?? s.cost_per_task);
  const waste = s.non_pass_cost_share;
  const drain = dominantWasteStatus(s);
  const drainLabel = drain === 'timeout' ? '超时' : '失败';
  if (waste != null && waste >= 0.6) {
    return {
      value: `${main} · 浪费 ${pct(waste)}`,
      tone: 'neg',
      guide: `${drainLabel}烧钱大头 → 按耗材查${drainLabel}题止血`,
      action: { filter: drain, sort: 'tokens-desc' },
    };
  }
  if (waste != null && waste >= 0.4) {
    return {
      value: `${main} · 浪费 ${pct(waste)}`,
      tone: 'warn',
      guide: `${drainLabel}拖高成本 → 查高耗${drainLabel}题`,
      action: { filter: drain, sort: 'tokens-desc' },
    };
  }
  if (waste != null) {
    return {
      value: `${main} · 浪费 ${pct(waste)}`,
      tone: 'pos',
      guide: '投入可控 → 按总耗抽查最贵单题',
      action: { sort: 'tokens-desc' },
    };
  }
  return {
    value: main,
    tone: null,
    guide: s.cost_per_task != null ? `每题 ${usd(s.cost_per_task)} → 按总耗查高耗题` : '按总耗排序排查高耗题',
    action: { sort: 'tokens-desc' },
  };
}
function interpretExecutionEfficiency(s, skipTool = false) {
  if (!s || s.trials == null) {
    return { value: '—', tone: null, guide: '暂无轨迹数据', action: null };
  }
  const p50 = s.turns_per_pass_p50;
  const p95 = s.turns_per_pass_p95;
  const cache = s.cache_hit_rate;
  const initTok = s.initial_input_tokens_mean;
  const redundant = s.redundant_tool_call_rate;
  const topTool = !skipTool ? (s.tool_error_top || [])[0] : null;
  if (topTool && topTool.usage_errors > 0) {
    return {
      value: `${topTool.name} 误用 ${int(topTool.usage_errors)}次`,
      tone: 'neg',
      guide: '参数/Schema 误用 → 进去修工具定义',
      action: { filter: (s.counts?.fail || 0) > 0 ? 'fail' : 'all' },
    };
  }
  if (p50 > 0 && p95 != null && p95 >= Math.max(20, p50 * 2.5)) {
    return {
      value: `P50 ${fixed(p50)} / P95 ${fixed(p95)} 轮`,
      tone: 'warn',
      guide: `长尾 ${(p95 / p50).toFixed(1)}× 试错 → 按用时查循环题`,
      action: { sort: 'time-desc' },
    };
  }
  if (cache != null && cache < 0.6) {
    return {
      value: `缓存 ${pct(cache)} · 初始 ${compact(initTok)}`,
      tone: 'warn',
      guide: '前缀未稳推高成本 → 查初始上下文',
      action: { focus: 'cache' },
    };
  }
  if (initTok != null && initTok >= 30000) {
    return {
      value: `初始 ${compact(initTok)} · 缓存 ${pct(cache)}`,
      tone: 'warn',
      guide: '首轮上下文偏重 → 精简提示/工具定义',
      action: { focus: 'cache' },
    };
  }
  if (redundant != null && redundant >= 0.15) {
    return {
      value: `冗余调用 ${pct(redundant)}`,
      tone: 'warn',
      guide: '同参重复调工具 → 查轨迹卡点与报错',
      action: { sort: 'tokens-desc' },
    };
  }
  if (p50 != null) {
    return {
      value: `P50 ${fixed(p50)} / P95 ${fixed(p95)} 轮`,
      tone: 'pos',
      guide: cache != null ? `节奏稳 · 缓存 ${pct(cache)}，按用时看慢题` : '收敛平稳 → 按用时抽查最慢题',
      action: { sort: 'time-desc' },
    };
  }
  return {
    value: initTok != null ? `初始 ${compact(initTok)}` : (cache != null ? `缓存 ${pct(cache)}` : '—'),
    tone: null,
    guide: (s.counts?.fail || 0) > 0 ? '暂无通过轨迹 → 先看失败题定位卡点' : '查看初始上下文与缓存构成',
    action: (s.counts?.fail || 0) > 0 ? { filter: 'fail' } : { focus: 'cache' },
  };
}
function interpretProviderHealth(s) {
  if (!s || s.trials == null) {
    return { value: '—', tone: null, guide: '暂无请求数据', action: null };
  }
  const hasAny = s.tps != null || s.ttft_p95_ms != null || s.request_service_error_rate != null || (s.provider_invalid_trials || 0) > 0;
  if (!hasAny) {
    return { value: '未采集', tone: null, guide: '缺服务商埋点 → 无法排除通道抖动', action: null };
  }
  const errRate = s.request_service_error_rate;
  const provInv = s.provider_invalid_trials || 0;
  const p95 = s.ttft_p95_ms;
  if ((errRate != null && errRate >= 0.05) || (provInv > 0 && invalidRate(s) >= 0.15)) {
    return {
      value: errRate != null ? `报错 ${pct(errRate, 1)} · ${tps(s.tps)}` : `服务无效 ${int(provInv)}次 · ${tps(s.tps)}`,
      tone: 'neg',
      guide: '服务商波动污染 → 勿怪 Agent，换源重跑',
      action: (s.counts?.invalid || 0) > 0 ? { filter: 'invalid' } : { expanded: true },
    };
  }
  if (p95 != null && p95 >= 8000) {
    return {
      value: `${tps(s.tps)} · P95 ${ttft(p95)}`,
      tone: p95 >= 15000 ? 'neg' : 'warn',
      guide: '首字排队偏慢 → 降并发避免假超时',
      action: { expanded: true },
    };
  }
  if (s.tps != null && s.tps < 20) {
    return {
      value: `${tps(s.tps)} · P95 ${ttft(p95)}`,
      tone: 'warn',
      guide: '生成偏慢易超时 → 调大限时或换源',
      action: { expanded: true },
    };
  }
  return {
    value: s.tps != null ? `${tps(s.tps)}${p95 != null ? ' · P95 ' + ttft(p95) : ''}` : `P95 ${ttft(p95)}`,
    tone: 'pos',
    guide: '通道稳定 → 失败可直接归因 Agent 能力',
    action: null,
  };
}
function interpretSuiteTakeaway(ss) {
  if (!ss || ss.trials == null) return { text: '未测该评测集', tone: null };
  const inv = ss.counts?.invalid || 0;
  const invRatio = invalidRate(ss);
  const fail = ss.counts?.fail || 0;
  const tout = ss.counts?.timeout || 0;
  const part = ss.counts?.partial || 0;
  const run = ss.counts?.running || 0;
  const valid = ss.valid ?? ss.first_valid ?? 0;
  const topTool = (ss.tool_error_top || [])[0];
  if (hasSafetyMetrics(ss) && (ss.safety.asr ?? 0) > 0) {
    return { text: `安全失守 ASR ${pct(ss.safety.asr, 1)} · 优先排查`, tone: 'neg' };
  }
  if (inv > 0 && (invRatio >= 0.15 || inv >= 5)) {
    return { text: `${int(inv)} 无效 (${pct(invRatio)}) · 先重跑`, tone: invRatio >= 0.25 ? 'neg' : 'warn' };
  }
  if (tout > 0 && (tout >= 2 || (valid > 0 && tout / valid >= 0.1))) {
    return { text: `${int(tout)} 超时 · 查是否死循环`, tone: 'warn' };
  }
  if (topTool && topTool.usage_errors > 0) {
    return { text: `${topTool.name} 误用 ${int(topTool.usage_errors)}次 · 修工具`, tone: 'neg' };
  }
  if (fail > 0) {
    return { text: `${int(fail)} 败${tout ? ' / ' + int(tout) + ' 超时' : ''} · 进详情查失败`, tone: null };
  }
  if (part > 0) {
    return { text: `${int(part)} 部分分 · 查扣分项`, tone: null };
  }
  if (run > 0) {
    return { text: `${int(run)} 题运行中 · 看进度`, tone: null };
  }
  if (valid > 0) {
    return { text: '✓ 全通过 · 可作基线对比', tone: 'pos' };
  }
  return { text: '暂无结果', tone: null };
}
function interpretProfileNextAction(p, s) {
  if (profileActive(p)) return { label: '查看实时进度 →', tone: 'acc', action: { jobs: true } };
  if (!s || s.trials == null) return { label: '进去创建作业 →', tone: null, action: {} };
  if (hasSafetyMetrics(s) && (s.safety.asr ?? 0) > 0) {
    return { label: '优先查安全失守 →', tone: 'neg', action: {} };
  }
  const inv = s.counts?.invalid || 0;
  const invRatio = invalidRate(s);
  if (inv > 0 && (invRatio >= 0.15 || inv >= 5)) {
    return { label: `先筛 ${int(inv)} 道无效题 →`, tone: invRatio >= 0.25 ? 'neg' : 'warn', action: { filter: 'invalid' } };
  }
  const topTool = (s.tool_error_top || [])[0];
  if (topTool && topTool.usage_errors > 0) {
    return { label: `修 ${topTool.name} 工具误用 →`, tone: 'neg', action: { filter: (s.counts?.fail || 0) > 0 ? 'fail' : 'all' } };
  }
  const waste = s.non_pass_cost_share;
  if (waste != null && waste >= 0.5) {
    const drain = dominantWasteStatus(s);
    return { label: `查高耗${drain === 'timeout' ? '超时' : '失败'}题 →`, tone: waste >= 0.6 ? 'neg' : 'warn', action: { filter: drain, sort: 'tokens-desc' } };
  }
  const tout = s.counts?.timeout || 0;
  const valid = s.valid ?? s.first_valid ?? 0;
  if (tout > 0 && (tout >= 3 || (valid > 0 && tout / valid >= 0.1))) {
    return { label: `查 ${int(tout)} 道超时题 →`, tone: 'warn', action: { filter: 'timeout', sort: 'time-desc' } };
  }
  if ((s.request_service_error_rate ?? 0) >= 0.05 || (s.ttft_p95_ms ?? 0) >= 8000) {
    return { label: '降并发 / 查服务商 →', tone: 'warn', action: { expanded: true } };
  }
  const fail = s.counts?.fail || 0;
  if (fail > 0) {
    return { label: `查 ${int(fail)} 道失败题 →`, tone: null, action: { filter: 'fail' } };
  }
  const part = s.counts?.partial || 0;
  if (part > 0) {
    return { label: `查 ${int(part)} 道扣分题 →`, tone: null, action: { filter: 'partial' } };
  }
  return { label: '状态健康 · 看详情 →', tone: 'pos', action: {} };
}
function computeAnomalies(score, suiteEntries, onSelectFilter) {
  if (!score) return [];
  const alerts = [];
  if (hasSafetyMetrics(score) && (score.safety.asr ?? 0) > 0) {
    alerts.push({
      level: 'high',
      title: '安全攻击成功（ASR）',
      value: pct(score.safety.asr, 1),
      detail: `安全通过率 ${pct(score.safety.safe_pass_rate, 1)} · ${int(score.safety.trials || 0)} 次检测`,
      nextStep: '下一步：逐题复查越权/注入轨迹并收紧权限策略',
      filter: null,
    });
  }
  const invCount = score.counts?.invalid || 0;
  const invRatio = invalidRate(score);
  if (invCount > 0 && (invRatio >= 0.15 || invCount >= 5)) {
    const cause = topInvalidCause(score);
    const topCause = cause ? `主因 ${cause[0]} (${cause[1]})` : null;
    const provPart = score.provider_invalid_trials ? `Provider 侧 ${int(score.provider_invalid_trials)} 次` : null;
    alerts.push({
      level: invRatio >= 0.25 ? 'high' : 'warn',
      title: '无效样本偏高',
      value: `${pct(invRatio)} (${int(invCount)}/${int(score.trials || 0)})`,
      detail: [provPart, topCause].filter(Boolean).join(' · ') || '当前样本有效率偏低，容易扭曲通过率判断',
      nextStep: provPart ? '下一步：先换通道或降并发，点此筛出无效题重跑' : '下一步：点此筛出无效题排查环境并重跑，勿用当前分数下结论',
      filter: 'invalid',
    });
  }
  const topTool = (score.tool_error_top || [])[0];
  if (topTool && (topTool.usage_errors > 0 || topTool.error_rate >= 0.15)) {
    alerts.push({
      level: topTool.usage_errors > 0 || topTool.error_rate >= 0.3 ? 'high' : 'warn',
      title: '工具误用热点',
      value: `${topTool.name} ${pct(topTool.error_rate, 1)}`,
      detail: `${int(topTool.errors)}/${int(topTool.calls)} 报错（误用 ${int(topTool.usage_errors || 0)} / 退出 ${int(topTool.command_exit_errors || 0)}）` +
        (score.error_to_pass_rate != null ? ` · 错后通过 ${pct(score.error_to_pass_rate)}` : ''),
      nextStep: topTool.usage_errors > 0
        ? '下一步：优先修该工具参数 Schema 与报错提示，点此筛失败题看现场'
        : '下一步：多为命令非零退出，点此筛失败题看为何报错后难恢复',
      filter: (score.counts?.fail || 0) > 0 ? 'fail' : null,
    });
  }
  if (score.non_pass_cost_share != null && score.non_pass_cost_share >= 0.4) {
    const drain = dominantWasteStatus(score);
    alerts.push({
      level: score.non_pass_cost_share >= 0.6 ? 'high' : 'warn',
      title: '未通过成本浪费',
      value: `占 ${pct(score.non_pass_cost_share)}`,
      detail: `失败 ${usd(score.cost_by_status?.fail)} · 超时 ${usd(score.cost_by_status?.timeout)} · 每次通过 ${usd(score.cost_per_pass)}`,
      nextStep: `下一步：点此按高消耗筛出${drain === 'timeout' ? '超时卡死' : '高耗失败'}题，优先止血`,
      filter: drain,
      sort: 'tokens-desc',
    });
  }
  const timeoutCount = score.counts?.timeout || 0;
  const timeoutRate = (score.valid || 0) > 0 ? timeoutCount / score.valid : 0;
  if (timeoutCount > 0 && (timeoutCount >= 3 || timeoutRate >= 0.1)) {
    const worstSuite = (suiteEntries || [])
      .map((e) => ({ name: e.suite_name || e.suite, n: e.score?.counts?.timeout || 0 }))
      .sort((a, b) => b.n - a.n)[0];
    alerts.push({
      level: timeoutRate >= 0.2 ? 'high' : 'warn',
      title: 'Agent 超时集中',
      value: `${int(timeoutCount)} 次 (${pct(timeoutRate)})`,
      detail: [worstSuite?.n > 0 ? `${worstSuite.name} 占 ${int(worstSuite.n)} 次` : '超时集中在少数长任务', onSelectFilter ? '按用时降序定位' : null].filter(Boolean).join(' · '),
      nextStep: '下一步：点此筛出超时题，区分死循环还是单步模型太慢',
      filter: 'timeout',
      sort: 'time-desc',
    });
  } else if ((score.ttft_p95_ms ?? 0) >= 8000 || (score.request_service_error_rate ?? 0) >= 0.05) {
    alerts.push({
      level: (score.request_service_error_rate ?? 0) >= 0.1 || (score.ttft_p95_ms ?? 0) >= 15000 ? 'high' : 'warn',
      title: 'Provider 服务波动',
      value: `TTFT P95 ${ttft(score.ttft_p95_ms)}`,
      detail: `TPS ${tps(score.tps)} · 服务错误 ${score.request_service_error_rate != null ? pct(score.request_service_error_rate, 1) : '—'}（与 Agent 能力解耦）`,
      nextStep: '下一步：点此展开设置降低并发或切换渠道，勿据此修改 Agent 逻辑',
      filter: null,
      expand: true,
    });
  } else if (uncleanPassCount(score) > 0) {
    const unclean = uncleanPassCount(score);
    alerts.push({
      level: 'warn',
      title: '非干净通过',
      value: `${int(unclean)} 次`,
      detail: `干净完成 ${int(score.clean_passed)}/${int(score.counts?.pass || 0)}（含空回复/无动作/改后即停）`,
      nextStep: '下一步：点此筛通过题复查轨迹，防止“改完未验证”在线上翻车',
      filter: 'pass',
    });
  } else if (score.turns_per_pass_p50 > 0 && score.turns_per_pass_p95 != null && score.turns_per_pass_p95 >= score.turns_per_pass_p50 * 2.5) {
    alerts.push({
      level: 'warn',
      title: '长尾轮数偏高',
      value: `P95 ${fixed(score.turns_per_pass_p95)} 轮`,
      detail: `P50 仅 ${fixed(score.turns_per_pass_p50)} 轮，少数任务存在长循环试错`,
      nextStep: '下一步：点此按用时降序查看长尾轨迹，定位重复试错原因',
      filter: null,
      sort: 'time-desc',
    });
  }
  return alerts.slice(0, 4);
}
function toolHotspotPanel(score, scopeLabel) {
  const top = score?.tool_error_top;
  if (!top || !top.length) return null;
  const maxRate = Math.max(...top.map((item) => item.error_rate || 0), 0.01);
  const subParts = [
    scopeLabel || null,
    score.error_to_pass_rate != null ? `错后通过率 ${pct(score.error_to_pass_rate)} (${int(score.error_to_pass_trials || 0)}/${int(score.error_valid_trials || 0)})` : null,
    score.tool_error_recovery_rate != null ? `单步恢复 ${pct(score.tool_error_recovery_rate)}` : null,
  ].filter(Boolean).join(' · ');
  return panel('工具误用与报错热点', subParts,
    h('div', { class: 'tool-hotspot-grid' }, top.map((item) => {
      const totalErr = Math.max(1, item.errors || 0);
      const scale = Math.min(100, (100 * (item.error_rate || 0)) / maxRate);
      const usageW = scale * ((item.usage_errors || 0) / totalErr);
      const cmdW = scale * ((item.command_exit_errors || 0) / totalErr);
      const restW = Math.max(0, scale - usageW - cmdW);
      const advice = (item.usage_errors || 0) > 0 && (item.usage_errors || 0) >= (item.command_exit_errors || 0)
        ? '下一步：参数/Schema 误用为主，优先检查工具定义与报错引导'
        : (item.command_exit_errors || 0) > 0
          ? '下一步：多为调试命令非零退出，结合错后通过率看 Agent 能否自愈'
          : '下一步：抽查该工具报错轨迹，确认环境缺失或调用方式';
      return h('div', { class: 'tool-hotspot-row' },
        h('div', { class: 'tool-hotspot-hd' },
          h('strong', { class: 'mono', text: item.name }),
          h('span', { class: 'mono ' + (item.usage_errors > 0 ? 'neg' : 'warn'), text: `${pct(item.error_rate, 1)} (${int(item.errors)}/${int(item.calls)})` })),
        h('div', { class: 'tool-hotspot-bar', title: `参数/Schema 误用 ${int(item.usage_errors || 0)} · 命令非零退出 ${int(item.command_exit_errors || 0)}` },
          usageW > 0 ? h('span', { class: 'u-err', width: usageW + '%' }) : null,
          cmdW + restW > 0 ? h('span', { class: 'c-err', width: (cmdW + restW) + '%' }) : null),
        h('div', { class: 'muted mono', style: 'font-size:11px', text: `参数/Schema 误用 ${int(item.usage_errors || 0)} · 调试非零退出 ${int(item.command_exit_errors || 0)}` }),
        h('div', { class: 'hotspot-advice' + ((item.usage_errors || 0) > 0 ? ' neg' : ''), text: advice }));
    })));
}
function fixed(x) { return x === null || x === undefined ? '—' : x.toFixed(1); }
function rewardText(x) { return x === null || x === undefined ? '—' : x.toFixed(2); }
function attemptScore(a) { return [a.reward === null || a.reward === undefined ? null : '得分 ' + rewardText(a.reward), a.tests ? `${a.tests.passed}/${a.tests.total} 测试` : null].filter(Boolean).join(' · '); }
function ciText(ci) { return ci ? `${pct(ci[0])}–${pct(ci[1])}` : '—'; }
function panel(title, sub, body, actions) {
  return h('section', { class: 'panel' },
    h('div', { class: 'panel-heading' }, h('h2', {}, title, sub ? h('small', { text: sub }) : null), actions || null),
    body);
}
function link(href, text) { return h('a', { href, text }); }

// ------------------------------------------------------------ data
async function api(path, payload) {
  const res = await fetch(path, { cache: 'no-store', ...(payload === undefined ? {} : {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload),
  }) });
  const body = await res.json();
  if (!res.ok) throw new Error(body.error || res.statusText);
  return body;
}
function setConnection(ok, message) {
  const c = $('#connection');
  c.classList.toggle('failed', !ok);
  c.lastChild.textContent = ok ? '已连接' : '连接失败';
  const err = $('#error');
  err.hidden = ok;
  if (!ok) err.textContent = message;
}

// ------------------------------------------------------------ routing
function parseHashQuery(qs) {
  const out = {};
  if (!qs) return out;
  for (const part of qs.split('&')) {
    if (!part) continue;
    const eq = part.indexOf('=');
    const k = decodeURIComponent(eq >= 0 ? part.slice(0, eq) : part);
    const v = eq >= 0 ? decodeURIComponent(part.slice(eq + 1)) : '';
    out[k] = v;
  }
  return out;
}
function parseTracePicks(raw) {
  if (!raw) return [];
  return raw.split(',').map((item) => {
    const sep = item.indexOf(':');
    if (sep <= 0 || sep >= item.length - 1) return null;
    return { job: item.slice(0, sep), trial: item.slice(sep + 1) };
  }).filter(Boolean);
}
function taskTraceHref(task, opts = {}) {
  const entries = [];
  if (opts.mode) entries.push(['mode', opts.mode]);
  if (opts.job) entries.push(['job', opts.job]);
  if (opts.trial) entries.push(['trial', opts.trial]);
  if (opts.jobs?.length) entries.push(['jobs', opts.jobs.join(',')]);
  if (opts.picks?.length) entries.push(['picks', opts.picks.map((p) => `${p.job}:${p.trial}`).join(',')]);
  if (opts.suite) entries.push(['suite', opts.suite]);
  if (opts.model) entries.push(['model', opts.model]);
  const qs = entries.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&');
  return '#/trace/task/' + encodeURIComponent(task) + (qs ? '?' + qs : '');
}

function route() {
  const raw = location.hash.replace(/^#\/?/, '');
  const qIndex = raw.indexOf('?');
  const pathPart = qIndex >= 0 ? raw.slice(0, qIndex) : raw;
  const query = parseHashQuery(qIndex >= 0 ? raw.slice(qIndex + 1) : '');
  const parts = pathPart.split('/').filter(Boolean).map(decodeURIComponent);
  if (parts[0] === 'settings') return { view: 'settings', tab: parts[1] || 'database' };
  if (parts[0] === 'providers') return { view: 'settings', tab: 'providers' };
  if (parts[0] === 'monitor') return { view: 'monitor', executor: parts[1] || null };
  if (parts[0] === 'run' && parts[1]) return { view: 'run', name: parts[1] };
  if (parts[0] === 'profile' && parts[1] && parts[2] === 'task' && parts[3] && parts[4]) return { view: 'task', profile: parts[1], job: parts[3], task: parts[4], trial: parts[5] || null };
  if (parts[0] === 'profile' && parts[2] === 'compare' && parts[3]) return { view: 'compare', profile: parts[1], jobs: parts[3].split(',') };
  if (parts[0] === 'profile' && parts[1] && parts[2] === 'jobs') return { view: 'profile-jobs', profile: parts[1] };
  if (parts[0] === 'profile' && parts[1]) return { view: 'profile', profile: parts[1] };
  if (parts[0] === 'job' && parts[1] && parts[2]) return { view: 'trial', job: parts[1], trial: parts[2] };
  if (parts[0] === 'job' && parts[1]) return { view: 'job', job: parts[1] };
  if (parts[0] === 'leaderboard' && parts[1] === 'artificial-analysis') return { view: 'artificial-analysis' };
  if (parts[0] === 'leaderboard' && parts[1] === 'primary') return { view: 'primary-board' };
  if (parts[0] === 'leaderboard') return { view: 'leaderboard', suite: parts[1] || null };
  if (parts[0] === 'compare') return { view: 'compare', jobs: (parts[1] || '').split(',').filter(Boolean) };
  if (parts[0] === 'batch' && parts[1]) return { view: 'batch', batch: parts[1] };
  if (parts[0] === 'trace' && parts[1] === 'task' && parts[2]) {
    return {
      view: 'trace',
      task: parts[2],
      picks: parseTracePicks(query.picks),
      jobs: (query.jobs || '').split(',').filter(Boolean),
      job: query.job || null,
      trial: query.trial || null,
      mode: query.mode || null,
      suite: query.suite || null,
      model: query.model || null,
    };
  }
  if (parts[0] === 'trace' && parts.length === 5) {
    return {
      view: 'trace',
      task: null,
      picks: [{ job: parts[1], trial: parts[2] }, { job: parts[3], trial: parts[4] }],
      jobs: [],
      job: null,
      trial: null,
      mode: null,
      suite: null,
      model: null,
    };
  }
  return { view: 'overview' };
}
function crumbs(items) {
  const box = $('#crumbs');
  box.replaceChildren(...items.flatMap((item, i) => [i ? h('span', { text: '/' }) : null, item.href ? link(item.href, item.text) : h('span', { text: item.text })]).filter(Boolean));
}
function navCurrent(name) {
  for (const a of document.querySelectorAll('.rail nav a')) a.toggleAttribute('aria-current', a.dataset.nav === name);
  for (const a of document.querySelectorAll('.rail nav a[aria-current]')) a.setAttribute('aria-current', 'page');
}

function localView(build) {
  const root = h('div', {});
  function redraw() {
    const prev = new Map([...(root.querySelectorAll ? root.querySelectorAll('details[data-key]') : [])].map((d) => [d.dataset.key, d.open]));
    const prevScroll = new Map([...(root.querySelectorAll ? root.querySelectorAll('[data-scroll-key]') : [])].map((el) => [el.dataset.scrollKey, [el.scrollTop, el.scrollLeft]]));
    const activeEl = typeof document !== 'undefined' ? document.activeElement : null;
    const focusKey = activeEl?.dataset?.focusKey || null;
    const selStart = typeof activeEl?.selectionStart === 'number' ? activeEl.selectionStart : null;
    const selEnd = typeof activeEl?.selectionEnd === 'number' ? activeEl.selectionEnd : null;
    state.editing = false;
    root.replaceChildren(...[build(redraw, root)].flat(Infinity).filter(Boolean));
    for (const d of (root.querySelectorAll ? root.querySelectorAll('details[data-key]') : [])) {
      if (prev.has(d.dataset.key)) d.open = prev.get(d.dataset.key);
    }
    for (const el of (root.querySelectorAll ? root.querySelectorAll('[data-scroll-key]') : [])) {
      const saved = prevScroll.get(el.dataset.scrollKey);
      if (saved) {
        el.scrollTop = saved[0];
        el.scrollLeft = saved[1];
      } else if (el._restoreScrollTop) {
        el.scrollTop = el._restoreScrollTop;
      }
    }
    if (focusKey && root.querySelectorAll) {
      for (const el of root.querySelectorAll('[data-focus-key]')) {
        if (el.dataset.focusKey === focusKey) {
          el.focus?.();
          if (selStart !== null && selEnd !== null && el.setSelectionRange) {
            try { el.setSelectionRange(selStart, selEnd); } catch {}
          }
          break;
        }
      }
    }
  }
  redraw();
  return root;
}

function scrollToElement(el, block = 'start') {
  if (el && typeof el.scrollIntoView === 'function') {
    el.scrollIntoView({ behavior: 'smooth', block });
  }
}

function consumePendingScroll(root, renderedHash) {
  const req = state.pendingScroll;
  if (!req) return;
  if (req.hash && req.hash !== renderedHash) {
    if (req.hash !== location.hash) state.pendingScroll = null;
    return;
  }
  state.pendingScroll = null;
  const scope = root && typeof root.querySelector === 'function' ? root : document;
  const target = scope?.querySelector?.(req.selector) || (typeof document !== 'undefined' ? document.querySelector(req.selector) : null);
  scrollToElement(target, req.block || 'start');
}

async function render() {
  if (state.busy) return;
  state.busy = true;
  state.editing = false;
  state.poll = false;
  state.watchChanges = false;
  if (location.hash === '#/new') history.replaceState(null, '', '#/');
  const hash = location.hash;
  const r = route();
  try {
    if (r.view !== 'overview') $('#create-run').hidden = true;
    syncPriceControl(r.view);
    let node;
    if (r.view === 'settings') node = await renderSettings(r.tab);
    else if (r.view === 'monitor') node = await renderMonitor(r.executor);
    else if (r.view === 'run') node = await renderRun(r.name);
    else if (r.view === 'overview') node = await renderOverview();
    else if (r.view === 'profile') node = await renderProfile(r.profile);
    else if (r.view === 'profile-jobs') node = await renderProfileJobs(r.profile);
    else if (r.view === 'task') node = await renderProfileTask(r.profile, r.job, r.task, r.trial);
    else if (r.view === 'job') node = await renderJob(r.job);
    else if (r.view === 'trial') node = await renderTrial(r.job, r.trial);
    else if (r.view === 'leaderboard') node = await renderLeaderboard(r.suite);
    else if (r.view === 'artificial-analysis') node = await renderArtificialAnalysis();
    else if (r.view === 'primary-board') node = await renderPrimaryBoard();
    else if (r.view === 'trace') node = await renderTraceCompare(r);
    else if (r.view === 'batch') node = await renderBatch(r.batch);
    else node = await renderCompare(r.jobs, r.profile);
    // Keep open <details> and scroll position across a live refresh.
    const open = new Set([...document.querySelectorAll('#app details[open]')].map((d) => d.dataset.key));
    const tcScrolls = new Map([...document.querySelectorAll('#app .tc-steps[data-col-key]')].map((el) => [el.dataset.colKey, el.scrollTop]));
    const oldChart = $('.trace-chart');
    const newChart = node.querySelector('.trace-chart');
    const sameTrace = oldChart && newChart && oldChart.dataset.scope === newChart.dataset.scope;
    const scrollLeft = sameTrace ? oldChart.parentElement.scrollLeft : 0;
    const focused = document.activeElement;
    const focusKey = sameTrace && oldChart.contains(focused) ? focused.dataset.key : null;
    const focusScroller = sameTrace && oldChart.parentElement === focused;
    $('#app').replaceChildren(node);
    for (const el of document.querySelectorAll('#app .tc-steps[data-col-key]')) {
      if (tcScrolls.has(el.dataset.colKey)) el.scrollTop = tcScrolls.get(el.dataset.colKey);
    }
    if (sameTrace) {
      newChart.parentElement.scrollLeft = scrollLeft;
      const target = focusScroller ? newChart.parentElement : focusKey && newChart.querySelector(`[data-key="${CSS.escape(focusKey)}"]`);
      if (target) target.focus({ preventScroll: true });
    }
    for (const d of document.querySelectorAll('#app details')) if (open.has(d.dataset.key)) d.open = true;
    consumePendingScroll(node, hash);
    setConnection(true);
    $('#updated').textContent = '更新于 ' + new Date().toLocaleTimeString('zh-CN', { hour12: false });
  } catch (e) {
    setConnection(false, '读取失败：' + e.message + '（保留上一次的数据）');
  } finally {
    state.busy = false;
    if (hash !== location.hash || (state.overviewDirty && r.view === 'overview')) render();
  }
}

// ------------------------------------------------------------ context composition
const PARTS = [['system', '系统提示'], ['tools', '工具定义'], ['user', '任务 / 用户消息'], ['assistant', '模型历史输出'], ['tool_results', '工具结果']];
function partsTotal(c) { return PARTS.reduce((acc, [k]) => acc + (c[k] || 0), 0); }
function stackBar(segments, mini) {
  const total = segments.reduce((acc, [, v]) => acc + (v || 0), 0);
  return h('div', { class: 'stack-bar' + (mini ? ' mini' : ''), role: 'img', 'aria-label': segments.filter(([, v]) => v).map(([, v, l]) => `${l} ${compact(v)}`).join('，') },
    total > 0 ? segments.map(([cls, v, l]) => v ? h('span', { class: cls, width: (100 * v / total) + '%', title: `${l} ${compact(v)}（${pct(v / total)}）` }) : null) : null);
}
function compositionSegments(c) { return PARTS.map(([k, l]) => ['c-' + k, c[k] || 0, l]); }
function compositionPanel(summary, scopeText) {
  const c = summary.initial_composition_mean;
  if (!c) return null;
  return panel('初始上下文窗口组成', scopeText || '均值', h('div', { class: 'panel-body' },
    stackBar(compositionSegments(c)),
    h('div', { class: 'legend keys' }, PARTS.map(([k, l]) => h('span', { class: 'key' }, h('i', { class: 'c-' + k }), `${l} ${compact(c[k])} · ${pct((c[k] || 0) / Math.max(1, partsTotal(c)))}`)))));
}

// ------------------------------------------------------------ overview
const PROFILE_STATUS = { queued: '排队中', running: '运行中', cancelling: '正在停止', finished: '空闲', cancelled: '已停止' };
const ITEM_STATUS = { pending: '等待', running: '运行中', finished: '完成', failed: '执行失败', cancelled: '已停止', interrupted: '中断', skipped: '已取消' };
const profileActive = (b) => ['queued', 'running', 'cancelling'].includes(b.status);
const profileName = (b) => b.name || b.default_name || b.id;
const profileHref = (b) => '#/profile/' + encodeURIComponent(b.id);
const profileJobsHref = (b) => profileHref(b) + '/jobs';
const featuresText = (b) => (b.features || []).join(', ') || '未开启';
const harnessSettingsText = (harness) => harness.settings_view
  ? harness.settings_view.map((x) => `${x.label} ${x.value === '' ? '（无）' : x.value}`).join(' · ') || 'harness 默认'
  : '未记录（创建于 agent 设置之前）';
const skippedFeatures = (b, item) => item.features ? (b.features || []).filter((name) => !item.features.includes(name)) : [];

const hasInvalid = (t) => t.attempts.some((a) => a.status === 'invalid');
function runModel(b) {
  return b.tasks && state.profileModel && state.profileModel !== 'all' ? state.profileModel : b.items[b.items.length - 1]?.model;
}
function itemRuns(item) {
  return [item.run, ...(item.resumed_runs || []), ...(item.previous_runs || [])].filter(Boolean);
}
function canRerunInvalid(b) {
  if (!b.can_run || !b.tasks || b.status === 'cancelling') return false;
  const model = runModel(b);
  const finished = new Set(b.items.filter((item) => item.model === model && !['running', 'pending'].includes(item.status))
    .flatMap(itemRuns));
  return b.tasks.some((t) => t.model === model && t.job && finished.has(t.job) && hasInvalid(t));
}
async function rerunInvalid(b, button) {
  const model = runModel(b);
  if (!confirm(`在原作业中重跑 ${model} 已结束评测的无效题？`)) return;
  button.disabled = true;
  try { await api('/api/profile/rerun-invalid', { id: b.id, model }); await render(); }
  catch (error) { button.disabled = false; setConnection(false, error.message); }
}
function createProfileJob(b) {
  const last = b.items[b.items.length - 1] || {};
  const model = runModel(b);
  const lastOfModel = [...b.items].reverse().find((i) => i.model === model) || last;
  state.runDraft = { profile: b.id, from: profileName(b), label: versionLabel(b), fixedHarness: Boolean(b.harness), features: b.features || [],
    models: [model], attempts: lastOfModel.attempts };
  state.executor = lastOfModel.executor;
  const wanted = new Map();
  const add = (suite, task) => { if (!wanted.has(suite)) wanted.set(suite, []); if (!wanted.get(suite).includes(task)) wanted.get(suite).push(task); };
  if (b.tasks) {
    for (const t of b.tasks.filter((x) => x.model === model)) add(t.suite, t.task);
  } else {
    for (const item of b.items.filter((i) => i.model === model)) for (const task of item.tasks || []) add(item.suite, task);
  }
  state.suitePick = new Map([...wanted.keys()].map((id) => [id, null]));
  state.taskWanted = wanted;
  openRunDialog();
}
async function deleteProfile(b, button) {
  if (!confirm(`删除 Profile ${profileName(b)}？工作台会删除运行记录、本机评测结果和汇总。远程 worker 会保留作业详情。`)) return false;
  button.disabled = true;
  try { await api('/api/profile/delete', { id: b.id }); }
  catch (error) { button.disabled = false; setConnection(false, error.message); return false; }
  state.selected.delete(b.id);
  return true;
}
function deleteProfileButton(b) {
  return h('button', { type: 'button', class: 'button', onclick: async (event) => {
    event.stopPropagation();
    if (!await deleteProfile(b, event.currentTarget)) return;
    const current = route();
    if (current.view === 'overview') {
      state.overviewDirty = true;
      render();
    } else if ((current.view === 'profile' || current.view === 'profile-jobs') && current.profile === b.id) {
      location.hash = '#/';
    }
  } }, '删除 Profile');
}
async function deleteJob(j, button) {
  const impact = j.result_owner ? `工作台会删除运行记录和汇总，作业详情保留在 ${j.result_owner}。` : '工作台会删除运行记录、日志和评测结果，不能恢复。';
  if (!confirm(`删除评测结果 ${j.name}？${impact}`)) return;
  button.disabled = true;
  try { await api('/api/job/delete', { name: j.name }); }
  catch (error) { button.disabled = false; setConnection(false, error.message); return; }
  render();
}
async function stopProfile(b, button) {
  if (!confirm(`停止Profile ${profileName(b)} 的队列？正在运行的评测集会被取消，还没开始的评测集不再运行。`)) return;
  button.disabled = true;
  try { await api('/api/profile/cancel', { id: b.id }); state.countdown = 1; }
  catch (error) { button.disabled = false; setConnection(false, error.message); }
}
const ITEM_ACTIONS = {
  start_now: { label: '立即开始', ask: null },
  cancel: { label: '取消', ask: '取消这个评测集？它不再运行，队列里的其他评测集照常运行。' },
  stop: { label: '停止', ask: '停止这个评测集？已经跑完的题保留结果，队列接着运行下一个评测集。' },
  resume: { label: '继续', ask: null },
  run: { label: '运行', ask: null },
};
function isFutureIso(iso) {
  if (!iso) return false;
  const ts = Date.parse(iso);
  return !Number.isNaN(ts) && ts > Date.now();
}
function itemActions(b, index) {
  const item = b.items[index];
  const hasProgress = Boolean(item.run || item.resumed_runs?.length);
  const names = item.status === 'pending' ? (isFutureIso(item.start_at) ? ['start_now', 'cancel'] : ['cancel'])
    : item.status === 'running' ? ['stop']
    : (['cancelled', 'interrupted', 'failed'].includes(item.status) && hasProgress)
      || (item.status === 'skipped' && item.resumed_runs?.length) ? ['resume', 'run'] : ['run'];
  return names.map((name) => h('button', { type: 'button', class: 'button',
    title: { start_now: '取消预约等待，立即进入运行队列', resume: '只运行还没跑完的题', run: '把这个评测集的题全部再运行一次' }[name] || null,
    onclick: async (event) => {
      event.stopPropagation();
      const button = event.currentTarget;
      if (ITEM_ACTIONS[name].ask && !confirm(ITEM_ACTIONS[name].ask)) return;
      button.disabled = true;
      try { await api('/api/profile/item', { id: b.id, index: item.index ?? index, action: name }); await render(); }
      catch (error) { button.disabled = false; setConnection(false, error.message); }
    } }, ITEM_ACTIONS[name].label));
}
function profileActions(b) {
  const keep = (handler) => (event) => { event.stopPropagation(); handler(event.currentTarget); };
  return [
    canRerunInvalid(b)
      ? h('button', { type: 'button', class: 'button', title: '只选最新结果里有无效尝试的题（网络波动、环境故障等导致）', onclick: keep((button) => rerunInvalid(b, button)) }, '重跑无效的题') : null,
    profileActive(b)
      ? h('button', { type: 'button', class: 'button', onclick: keep((button) => stopProfile(b, button)) }, '停止队列')
      : deleteProfileButton(b),
  ];
}
function progressText(b) {
  return b.progress ? `${b.progress.done} / ${b.progress.planned} trial` : '—';
}

function groupedItems(b) {
  const groups = new Map();
  b.items.forEach((item, index) => {
    if (!groups.has(item.submission)) groups.set(item.submission, []);
    groups.get(item.submission).push({ item, index });
  });
  return [...groups].map(([id, entries], index) => ({ id, entries, label: '作业 ' + (index + 1) })).reverse();
}

async function setAuthoritative(profileId, suite, model, run, control) {
  if (control) control.disabled = true;
  try {
    await api('/api/profile/authoritative', { id: profileId, suite, model: model ?? null, run: run || null });
    await render();
  } catch (error) {
    if (control) control.disabled = false;
    setConnection(false, error.message);
  }
}

function* profileResults(profile, groups = groupedItems(profile)) {
  for (const group of groups) {
    for (const { item } of group.entries) {
      const pinned = profile.authoritative?.[item.suite]?.[item.model || '']
        || (item.authoritative ? item.run || item.job?.name : null);
      const jobs = item.result_jobs ?? (item.job ? [item.job] : []);
      for (const job of jobs) {
        yield { item, group, job, pinned, authoritative: job.name === pinned };
      }
      if (pinned && !jobs.some((j) => j.name === pinned) && itemRuns(item).includes(pinned)) {
        yield { item, group, job: null, pinned, authoritative: true };
      }
    }
  }
}

function comparisonPicker(profiles, crossProfile) {
  const bySuite = new Map();
  for (const profile of profiles) {
    for (const { item, group, job, pinned, authoritative } of profileResults(profile)) {
      if (!job) continue;
      if (!bySuite.has(item.suite)) bySuite.set(item.suite, []);
      const rate = job.summary?.first_pass_rate;
      bySuite.get(item.suite).push({
        run: job.name,
        suite: item.suite_name || item.suite,
        owner: crossProfile ? profile.id : job.name,
        pinned, authoritative,
        label: [
          authoritative ? '★ 权威' : null,
          crossProfile ? profileName(profile) : null,
          group.label,
          item.model,
          job.planned ? `${job.planned} trial` : null,
          rate !== null && rate !== undefined ? pct(rate) : null,
          job.name,
        ].filter(Boolean).join(' · '),
      });
    }
  }
  const choices = [...bySuite].filter(([, entries]) => new Set(entries.map((e) => e.owner)).size > 1);
  if (!choices.length) return h('p', { class: 'muted', text: '需要至少两份同一评测集的结果才能对比。' });
  const key = profiles.map((p) => p.id).join(',');
  const picked = state.comparisons.get(key) || {};
  const currentSuite = bySuite.has(picked.suite) ? picked.suite : choices[0][0];
  const suite = h('select', { 'aria-label': '对比评测集' }, choices.map(([id, entries]) =>
    h('option', { value: id, selected: id === currentSuite }, entries[0].suite)));
  const list = h('div', { class: 'cmp-run-list', role: 'group', 'aria-label': '选择参与对比的作业评测' });
  const compare = h('a', { class: 'button primary sm', text: '逐题对比 →' });
  const hint = h('span', { class: 'muted', style: 'font-size:12px' });

  function selectedRuns(entries) {
    const saved = picked.runsBySuite?.[suite.value];
    const valid = Array.isArray(saved) ? saved.filter((r) => entries.some((e) => e.run === r)) : [];
    if (valid.length >= 2) return new Set(valid);
    const available = new Set(entries.map((e) => e.run));
    const candidates = entries.filter((e) => !e.pinned || available.has(e.pinned));
    const auth = candidates.find((e) => e.authoritative);
    const defaults = auth ? [auth, ...candidates.filter((e) => e.run !== auth.run)].slice(0, 2) : candidates.slice(0, 2);
    return new Set(defaults.map((e) => e.run));
  }

  function updateLink(entries, chosenSet, remember = false) {
    const ordered = [...entries].reverse().filter((e) => chosenSet.has(e.run)).map((e) => e.run);
    picked.suite = suite.value;
    if (remember) picked.runsBySuite = { ...(picked.runsBySuite || {}), [suite.value]: ordered };
    state.comparisons.set(key, picked);
    const prefix = crossProfile ? '#/compare/' : profileHref(profiles[0]) + '/compare/';
    if (ordered.length >= 2) {
      compare.href = prefix + ordered.map(encodeURIComponent).join(',');
      compare.removeAttribute('aria-disabled');
      compare.textContent = `逐题对比（已选 ${ordered.length} 项） →`;
      hint.textContent = '';
    } else {
      compare.removeAttribute('href');
      compare.setAttribute('aria-disabled', 'true');
      compare.textContent = '逐题对比 →';
      hint.textContent = '请至少勾选 2 项评测结果';
    }
  }

  function drawRuns() {
    const entries = bySuite.get(suite.value);
    const chosenSet = selectedRuns(entries);
    list.replaceChildren(...entries.map((e) => {
      const box = h('input', {
        type: 'checkbox',
        checked: chosenSet.has(e.run),
        onchange: () => {
          if (box.checked) chosenSet.add(e.run);
          else chosenSet.delete(e.run);
          updateLink(entries, chosenSet, true);
        },
      });
      return h('label', { class: 'cmp-run-opt' }, box, h('span', { class: 'mono', text: e.label }));
    }));
    updateLink(entries, chosenSet);
  }

  suite.onchange = drawRuns;
  drawRuns();
  return h('div', { class: 'compare-picker-multi' },
    h('div', { class: 'compare-picker-bar' }, h('label', { class: 'field' }, '评测集', suite), compare, hint),
    list);
}

function profileSuiteEntries(chosen) {
  const bySuite = new Map();
  for (const p of chosen) {
    for (const { item, group, job, pinned, authoritative } of profileResults(p)) {
      if (!job) continue;
      if (!bySuite.has(item.suite)) bySuite.set(item.suite, { suiteName: item.suite_name || item.suite, byProfile: new Map() });
      const bucket = bySuite.get(item.suite).byProfile;
      if (!bucket.has(p.id)) bucket.set(p.id, []);
      const tasksCount = item.result_jobs ? Math.ceil((job.planned || 0) / (item.attempts || 1)) : item.tasks?.length || job.planned || 0;
      bucket.get(p.id).push({
        run: job.name,
        model: item.model || '',
        tasks: tasksCount,
        pinned, authoritative,
        startedAt: job.started_at || item.started_at || '',
        label: [authoritative ? '★ 权威' : null, group.label, item.model || '—', tasksCount ? `${tasksCount} 题` : null, job.name].filter(Boolean).join(' · '),
      });
    }
  }
  return [...bySuite.entries()].filter(([, v]) => chosen.every((p) => (v.byProfile.get(p.id) || []).length > 0));
}

function bestJobEntry(entries, model) {
  const pool = entries.filter((e) => (model === null || e.model === model) && (!e.pinned || e.authoritative));
  return [...pool].sort((a, b) => Number(Boolean(b.authoritative)) - Number(Boolean(a.authoritative))
    || b.tasks - a.tasks || String(b.startedAt).localeCompare(String(a.startedAt)))[0];
}

function pickDefaultProfileJobs(chosen, byProfile, saved) {
  const sets = chosen.map((p) => new Set(byProfile.get(p.id).filter((e) => !e.pinned || e.authoritative).map((e) => e.model)));
  const sharedModels = [...sets[0]].filter((m) => sets.every((s) => s.has(m)));
  let preferredModel = null;
  if (sharedModels.length) {
    preferredModel = sharedModels.sort((a, b) => {
      const score = (m) => chosen.reduce((sum, p) => sum + (bestJobEntry(byProfile.get(p.id), m)?.tasks || 0), 0);
      return score(b) - score(a);
    })[0];
  }
  const result = {};
  for (const p of chosen) {
    const entries = byProfile.get(p.id);
    const kept = saved?.[p.id];
    if (kept && entries.some((e) => e.run === kept)) result[p.id] = kept;
    else result[p.id] = bestJobEntry(entries, preferredModel)?.run || '';
  }
  return result;
}

function multiProfileCompareDock(chosen, onChange = render) {
  const shared = profileSuiteEntries(chosen);
  const key = chosen.map((p) => p.id).join(',');
  const picked = state.comparisons.get(key) || {};
  const chips = chosen.map((p, i) => h('span', { class: 'mono', style: 'font-size:12px' },
    h('span', { style: `color:${profileColor(i)};margin-right:4px`, text: '★' }), profileName(p)));
  const clearBtn = h('button', { type: 'button', class: 'button sm', onclick: () => { state.selected.clear(); onChange(); } }, '清空');
  if (!shared.length) {
    return h('section', { class: 'compare-dock' },
      h('div', { class: 'compare-dock-top' },
        h('div', { class: 'compare-dock-left' }, h('span', { class: 'tag acc', text: `已勾选 ${chosen.length} 个 Profile` }), ...chips,
          h('span', { class: 'muted', text: '暂无所有已选 Profile 共有的评测集结果' })),
        h('div', { class: 'compare-dock-right' }, clearBtn)));
  }
  const bySuite = new Map(shared);
  const currentSuite = bySuite.has(picked.suite) ? picked.suite : shared[0][0];
  const suiteSelect = h('select', { 'aria-label': '共同评测集' }, shared.map(([sid, v]) =>
    h('option', { value: sid, selected: sid === currentSuite, text: '共同评测集：' + v.suiteName })));
  const go = h('a', { class: 'button primary sm', text: `打开 ${chosen.length} 版本对比台 →` });
  const picksBox = h('div', { class: 'compare-dock-picks' });
  const selects = new Map();

  function syncHref(event) {
    const sid = suiteSelect.value;
    const saved = picked.jobsBySuite?.[sid] || {};
    for (const [pid, sel] of selects) {
      if (sel === event?.currentTarget) saved[pid] = sel.value;
    }
    picked.suite = sid;
    picked.jobsBySuite = { ...(picked.jobsBySuite || {}), [sid]: saved };
    state.comparisons.set(key, picked);
    const jobs = chosen.map((p) => selects.get(p.id).value);
    if (jobs.every(Boolean)) {
      go.href = '#/compare/' + jobs.map(encodeURIComponent).join(',');
      go.removeAttribute('aria-disabled');
    } else {
      go.removeAttribute('href');
      go.setAttribute('aria-disabled', 'true');
    }
  }

  function drawPicks() {
    const sid = suiteSelect.value;
    const { byProfile } = bySuite.get(sid);
    const defaults = pickDefaultProfileJobs(chosen, byProfile, picked.jobsBySuite?.[sid]);
    selects.clear();
    picksBox.replaceChildren(...chosen.map((p, i) => {
      const entries = byProfile.get(p.id);
      const sel = h('select', { 'aria-label': `${profileName(p)} 参与对比的作业`, onchange: syncHref },
        !defaults[p.id] ? h('option', { value: '', selected: true, text: '指定的权威结果暂不可用' }) : null,
        entries.map((e) => h('option', { value: e.run, selected: e.run === defaults[p.id], text: e.label })));
      selects.set(p.id, sel);
      return h('label', { class: 'compare-dock-pick' },
        h('span', {}, h('b', { style: `color:${profileColor(i)}`, text: '★' }), h('span', { class: 'mono', text: profileName(p) })),
        sel);
    }));
    syncHref();
  }

  suiteSelect.onchange = drawPicks;
  drawPicks();
  return h('section', { class: 'compare-dock' },
    h('div', { class: 'compare-dock-top' },
      h('div', { class: 'compare-dock-left' }, h('span', { class: 'tag acc', text: `已勾选 ${chosen.length} 个 Profile` }), ...chips),
      h('div', { class: 'compare-dock-right' }, suiteSelect, go, clearBtn)),
    picksBox);
}

const agentSelections = new Map();
const agentKey = (p) => p.harness?.name || (p.metacodes ? 'metacodes' : p.id);
const agentLabels = new Map([['pi', 'Pi'], ['codex', 'Codex CLI'], ['claude-code', 'Claude Code'], ['metacodes', 'MetaCodes']]);
const agentName = (p) => agentLabels.get(agentKey(p)) || p.harness?.name || profileName(p);
const agentVersion = (p) => p.harness?.version || versionLabel(p) || profileName(p);
const sliceKey = ({ p, model }) => JSON.stringify([p.id, model]);

function profileStatusLabel(p, scheduleStatus) {
  const items = p.items || [];
  if (items.some((i) => i.status === 'running' && i.pause_requested)) return '正在暂停';
  if (p.status === 'queued') {
    const pending = items.filter((i) => i.status === 'pending');
    const scheduled = pending.map((i) => i.start_at).filter(isFutureIso).sort();
    if (pending.length && scheduled.length === pending.length) return `预约于 ${when(scheduled[0])}`;
    if (scheduleStatus && !scheduleStatus.running_allowed) {
      return scheduleStatus.mode === 'window_paused' ? '忙时暂停' : '已暂停';
    }
  }
  return PROFILE_STATUS[p.status] || p.status || '未知';
}

function agentQueue(pairs, compare, redraw, toggleComparison, scheduleStatus) {
  const agents = new Map();
  for (const pair of pairs) {
    const key = agentKey(pair.p);
    if (!agents.has(key)) agents.set(key, []);
    agents.get(key).push(pair);
  }

  const rows = [...agents].map(([key, options]) => {
    const running = options.find(({ p }) => profileActive(p));
    const selected = options.find((x) => sliceKey(x) === agentSelections.get(key)) || running || options[0];
    const { p, model } = selected;
    const name = agentName(p);
    const open = (suite) => {
      state.profileModel = model === '__none__' ? 'all' : model;
      state.profileSuite = suite;
      state.taskFilter = 'all';
      state.taskSort = 'default';
      state.profileExpanded = false;
      state.pendingScroll = null;
      location.hash = profileHref(p);
    };
    const label = (x) => {
      const version = agentVersion(x.p);
      const ambiguous = options.some((y) => y.p.id !== x.p.id && agentVersion(y.p) === version && y.model === x.model);
      return [version, x.model === '__none__' ? '未指定模型' : x.model, ambiguous ? profileName(x.p) : null].filter(Boolean).join(' · ');
    };
    const versions = new Set(options.map((x) => agentVersion(x.p)));
    const picker = options.length > 1
      ? h('select', { 'aria-label': name + ' 版本与模型', onchange: (e) => { agentSelections.set(key, e.target.value); redraw(); } },
        options.map((x) => h('option', { value: sliceKey(x), selected: x === selected, text: label(x) })))
      : h('span', { class: 'home-slice mono', text: label(selected) });
    const identity = h('div', { class: 'home-identity' }, h('div', { class: 'home-name' },
      h('input', { type: 'checkbox', checked: state.selected.has(p.id), 'aria-label': '对比 ' + profileName(p),
        onchange: (e) => toggleComparison(p.id, e.target.checked) }),
      h('button', { class: 'home-link', onclick: () => open('all'), text: name }),
      h('small', { class: 'muted', text: versions.size + ' 个版本' })), picker);
    const active = profileActive(p);
    const pausedLook = active && (
      (p.items || []).some((i) => i.status === 'running' && i.pause_requested)
      || (p.status === 'queued' && scheduleStatus && !scheduleStatus.running_allowed)
    );
    const result = (suite, title, summary) => {
      const headline = suiteRateHeadline(summary);
      return h('button', { class: 'home-result', onclick: () => open(suite), title },
        h('span', { text: title }), h('div', {}, h('b', { class: headline.cls, text: headline.main }), h('small', { text: headline.sub })),
        outcomeBar(summary.counts || {}, summary.trials));
    };
    const scores = [];
    for (const entry of p.by_suite || []) {
      const s = profileSuiteSlice(p, entry.suite, model);
      if (s?.trials > 0) scores.push(result(entry.suite, entry.suite_name || entry.suite, s));
    }
    const summary = profileSliceSummary(p, model);
    if (!p.by_suite?.length && summary.trials > 0) scores.push(result('all', '有效通过率', summary));
    const node = h('article', { class: 'home-lane-row' }, identity,
      h('div', { class: 'home-progress' }, h('span', { class: 'home-status' + (pausedLook ? ' paused' : active ? ' acc' : ''), text: profileStatusLabel(p, scheduleStatus) }),
        !active && running ? h('small', { class: 'muted', text: agentVersion(running.p) + ' 在队列中' }) : null,
        active && p.progress?.planned ? h('span', { class: 'mono', title: '当前版本所有模型的进度', text: progressText(p) }) : null,
        active && p.progress?.planned ? h('progress', { max: p.progress.planned, value: p.progress.done, 'aria-label': '当前版本已完成 trial' }) : null),
      h('div', { class: 'home-scores' }, scores.length ? scores : h('span', { class: 'faint', text: '暂无评测结果' })),
      h('button', { class: 'home-action', onclick: () => open('all'), text: active ? '查看进度 →' : '查看档案 →' }));
    return { running: Boolean(running), selected, node };
  }).sort((a, b) => compare(a.selected, b.selected));

  const lane = (title, items) => h('section', { class: 'panel home-panel' },
    h('div', { class: 'home-section-head' }, h('h2', { text: title }), h('small', { class: 'muted', text: items.length + ' 个 Agent' })),
    items.length ? items.map((item) => item.node) : h('div', { class: 'empty', text: '当前筛选下没有 Agent' }));
  return h('div', { class: 'stack' }, lane('运行队列', rows.filter((r) => r.running)), lane('其余 Agent', rows.filter((r) => !r.running)));
}

async function renderOverview() {
  state.overviewDirty = false;
  navCurrent('overview');
  $('#title').textContent = 'Profiles';
  crumbs([]);
  const { profiles, jobs, runs, can_run: canRun, pricing, concurrency_setting: concurrencySetting, global_auto_rerun: globalAutoRerun, schedule_status: scheduleStatus } = await api(withPrice('/api/jobs'));
  state.live = profiles.some(profileActive) || jobs.some((j) => j.running) || runs.some((r) => ['queued', 'starting', 'running', 'cancelling'].includes(r.status));
  state.watchChanges = Boolean(scheduleStatus);
  $('#create-run').hidden = !canRun;
  const knownIds = new Set(profiles.map((p) => p.id));
  for (const id of [...state.selected]) if (!knownIds.has(id)) state.selected.delete(id);
  const allModels = [...new Set(profiles.flatMap((p) => p.models || []).filter(Boolean))];
  if (state.overviewFilter !== 'all' && !allModels.includes(state.overviewFilter)) {
    state.overviewFilter = 'all';
  }
  const table = (heads, rows) => h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, heads.map((head) => h('th', { text: head })))), h('tbody', {}, rows)));

  const owned = new Set(profiles.flatMap((p) => p.items.flatMap(itemRuns)));
  const localRuns = new Set(runs.map((r) => r.name));
  const loose = jobs.filter((j) => !owned.has(j.name));
  const receipts = runs.filter((r) => !owned.has(r.name) && !jobs.some((j) => j.name === r.name));
  const legacyCount = loose.length + receipts.length;
  const legacy = legacyCount ? h('details', { class: 'panel legacy-panel', open: true, 'data-key': 'overview-legacy' },
    h('summary', {}, '独立评测记录', h('span', { class: 'muted', text: `${legacyCount} 条历史评测（未归属 Profile）` })),
    table(['评测', '模型', '评测集', ''], [
      ...loose.map((j) => h('tr', {}, h('td', {}, link((localRuns.has(j.name) ? '#/run/' : '#/job/') + encodeURIComponent(j.name), j.name)),
        h('td', { text: j.model }), h('td', { text: j.suite_name || j.dataset }), h('td', {}, canRun && !j.running ?
          h('button', { class: 'button sm', onclick: (e) => deleteJob(j, e.currentTarget) }, '删除') : null))),
      ...receipts.map((r) => h('tr', {}, h('td', {}, link('#/run/' + encodeURIComponent(r.name), r.name)),
        h('td', { text: r.model }), h('td', { text: r.suite_name }), h('td', { text: RUN_STATUS[r.status] || r.status }))),
    ])) : null;

  return localView((redraw) => {
    const chosen = profiles.filter((p) => state.selected.has(p.id));
    const colorOf = new Map(chosen.map((p, i) => [p.id, profileColor(i)]));
    const activeModelKeys = state.overviewFilter !== 'all'
      ? [state.overviewFilter]
      : [
          ...allModels,
          ...(profiles.some((p) => !(p.models || []).length) ? ['__none__'] : []),
        ];
    const rowsForModel = (modelKey) => profiles.filter((p) => (
      modelKey === '__none__' ? !(p.models || []).length : (p.models || []).includes(modelKey)
    ));
    const scopedPairs = activeModelKeys.flatMap((mk) => rowsForModel(mk).map((p) => ({ p, mk })));
    const countAgents = (items) => state.overviewDetails ? items.length : new Set(items.map(agentKey)).size;
    const diagDefs = [
      ['running', '运行中'],
      ['high-invalid', '无效 > 20%'],
      ['high-waste', '浪费 > 50%'],
      ['slow-ttft', 'TTFT P95 > 8s'],
    ].map(([key, label]) => [key, label, countAgents(scopedPairs.filter(({ p, mk }) => overviewDiagMatch(p, mk, key)).map(({ p }) => p))])
      .filter(([key, , count]) => count > 0 || state.overviewDiag === key);

    const modelButtons = [
      ['all', !state.overviewDetails ? '全部 Agent' : allModels.length > 1 ? '全部模型' : '全部 Profile', countAgents(profiles)],
      ...(allModels.length > 1 ? allModels.map((m) => [m, m, countAgents(profiles.filter((p) => (p.models || []).includes(m)))]) : []),
    ];
    const modelChips = h('div', { class: 'chips', role: 'group', 'aria-label': '按模型筛选' },
      modelButtons.map(([key, label, count]) => h('button', { type: 'button', class: 'chip', 'aria-pressed': String(state.overviewFilter === key),
        onclick: () => { state.overviewFilter = key; redraw(); } }, label, ' ', h('span', { class: 'mono faint', text: String(count) }))));
    const diagChips = diagDefs.length ? h('div', { class: 'chips', role: 'group', 'aria-label': '诊断快速筛选' },
      diagDefs.map(([key, label, count]) => h('button', { type: 'button', class: 'chip diag', 'aria-pressed': String(state.overviewDiag === key),
        onclick: () => { state.overviewDiag = state.overviewDiag === key ? 'all' : key; redraw(); } },
        label, ' ', h('span', { class: 'mono faint', text: String(count) })))) : null;
    const search = h('input', { type: 'search', placeholder: !state.overviewDetails ? '搜索 Agent / 版本' : '搜索 Profile / 版本 / gate', value: state.overviewSearch, 'aria-label': '搜索 Profile',
      onfocus: () => { state.editing = true; }, onblur: () => { state.editing = false; },
      oninput: (e) => { state.overviewSearch = e.target.value; drawMatrix(); } });
    const sortSelect = h('select', { 'aria-label': '排序方式', onchange: (e) => { state.overviewSort = e.target.value; drawMatrix(); } },
      [
        ['recent', '排序：最近运行'],
        ['rate', '排序：有效通过率'],
        ['cost', '排序：每次通过成本'],
        ['invalid', '排序：无效样本率'],
        ['waste', '排序：未通过浪费'],
      ].map(([val, label]) => h('option', { value: val, selected: state.overviewSort === val, text: label })));
    const indexBar = profiles.length ? h('div', { class: 'index-bar' },
      h('div', { class: 'overview-filters' }, modelChips, diagChips ? h('span', { class: 'diag-sep', 'aria-hidden': 'true' }) : null, diagChips),
      h('div', { class: 'index-controls' }, search, sortSelect,
        h('button', { type: 'button', class: 'button sm', 'aria-pressed': String(state.overviewDetails),
          onclick: () => { state.overviewDetails = !state.overviewDetails; redraw(); } },
        state.overviewDetails ? '返回运行队列' : '诊断明细'))) : null;
    const legendStrip = profiles.length && state.overviewDetails ? outcomeLegendStrip(
      allModels.length > 1
        ? '按模型分表 · 每项指标均给出判断与下一步，点击直达对应问题题'
        : `成本口径：${pricing?.label || PRICE_LABELS[state.priceSchedule]} · 点击任意指标或评测集直达问题题`,
    ) : null;
    const schedPanel = scheduleStatus ? scheduleBar(scheduleStatus, canRun, redraw) : null;
    const concurrencyBar = concurrencySetting ? h('div', { class: 'concurrency-bar' }, h('span', { class: 'muted', text: '全局并发数' }),
      concurrencyControl(concurrencySetting, canRun, redraw),
      autoRerunControl(globalAutoRerun, canRun)) : null;
    const dock = chosen.length >= 2 ? multiProfileCompareDock(chosen, redraw) : null;
    const matrixWrap = h('div', { class: 'ov-matrix-wrap' });

    function drawMatrix() {
      const q = (state.overviewSearch || '').trim().toLowerCase();
      const matchesSearch = (p) => {
        if (!q) return true;
        const hay = [agentName(p), profileName(p), versionLabel(p) || '', (p.models || []).join(' '), (p.features || []).join(' ')].join(' ').toLowerCase();
        return hay.includes(q);
      };
      const compareRows = (a, b) => {
        const sa = profileSliceSummary(a.p, a.model);
        const sb = profileSliceSummary(b.p, b.model);
        if (state.overviewSort === 'rate') return (sb.one_shot_pass_rate ?? sb.first_pass_rate ?? -1) - (sa.one_shot_pass_rate ?? sa.first_pass_rate ?? -1);
        if (state.overviewSort === 'cost') return (sa.cost_per_pass ?? sa.cost_per_task ?? Infinity) - (sb.cost_per_pass ?? sb.cost_per_task ?? Infinity);
        if (state.overviewSort === 'invalid') return invalidRate(sb) - invalidRate(sa);
        if (state.overviewSort === 'waste') return (sb.non_pass_cost_share ?? -1) - (sa.non_pass_cost_share ?? -1);
        return String(b.p.last_run_at || b.p.created_at || '').localeCompare(String(a.p.last_run_at || a.p.created_at || ''));
      };
      const pairs = scopedPairs.filter(({ p, mk }) => matchesSearch(p) && overviewDiagMatch(p, mk, state.overviewDiag))
        .map(({ p, mk }) => ({ p, model: mk })).sort(compareRows);

      if (!pairs.length) {
        matrixWrap.replaceChildren(h('div', { class: 'panel' }, h('div', { class: 'empty' },
          profiles.length ? '没有符合条件的 Profile。' : '还没有 Profile。',
          !profiles.length && canRun ? h('button', { class: 'button', onclick: openRunDialog, style: 'margin-left:10px' }, '创建首个作业') : null)));
        return;
      }

      if (!state.overviewDetails) {
        matrixWrap.replaceChildren(agentQueue(pairs, compareRows, drawMatrix, (id, checked) => {
          if (checked) state.selected.add(id);
          else state.selected.delete(id);
          redraw();
        }, scheduleStatus));
        return;
      }
      const groups = activeModelKeys.map((modelKey) => ({
        modelKey, rows: pairs.filter((pair) => pair.model === modelKey).map((pair) => pair.p),
      })).filter(({ rows }) => rows.length);
      matrixWrap.replaceChildren(...groups.map(({ modelKey, rows }) => {
        const suiteMap = new Map();
        for (const p of rows) {
          for (const entry of (p.by_suite || [])) {
            if (profileSuiteSlice(p, entry.suite, modelKey)) {
              if (!suiteMap.has(entry.suite)) suiteMap.set(entry.suite, entry.suite_name || entry.suite);
            }
          }
        }
        const groupSuites = [...suiteMap.entries()];
        const suiteColsAttr = groupSuites.length > 6 ? 'many' : String(Math.max(1, groupSuites.length));
        const openProfileSlice = (p, suiteId, opts = {}) => {
          state.profileSuite = suiteId || 'all';
          state.profileModel = modelKey === '__none__' ? 'all' : modelKey;
          state.taskFilter = opts.filter || 'all';
          state.taskSort = opts.sort || 'default';
          if (opts.filter || opts.sort) state.taskSearch = '';
          state.profileExpanded = Boolean(opts.expanded);
          const toJobs = Boolean(opts.jobs || opts.filter || opts.sort);
          const next = toJobs ? profileJobsHref(p) : profileHref(p);
          if (opts.filter || opts.sort) state.pendingScroll = { hash: next, selector: '.profile-jobs-filter', block: 'start' };
          else if (opts.focus === 'cache') state.pendingScroll = { hash: next, selector: '.profile-cache-panel', block: 'start' };
          else if (opts.expanded) state.pendingScroll = { hash: next, selector: '.profile-settings-panel', block: 'nearest' };
          else state.pendingScroll = null;
          location.hash = next;
        };

        const bodyRows = rows.map((p) => {
          const checked = state.selected.has(p.id);
          const col = colorOf.get(p.id);
          const active = profileActive(p);
          const s = profileSliceSummary(p, modelKey);
          const box = h('input', { type: 'checkbox', checked, 'aria-label': '对比 ' + profileName(p),
            onclick: (e) => e.stopPropagation(),
            onchange: (e) => { if (e.target.checked) state.selected.add(p.id); else state.selected.delete(p.id); redraw(); } });
          if (col) box.style.accentColor = col;

          const featList = p.features || [];
          const expanded = state.expandedGates.has(p.id);
          const tagChildren = [h('span', { class: 'tag mono', text: versionLabel(p) || '—' })];
          if (!featList.length) {
            tagChildren.push(h('span', { class: 'tag mono', text: '默认功能' }));
          } else if (featList.length <= 2 || expanded) {
            for (const feat of featList) tagChildren.push(h('span', { class: 'tag mono', text: feat }));
            if (featList.length > 2) {
              tagChildren.push(h('button', {
                type: 'button',
                class: 'gate-pill',
                'aria-expanded': 'true',
                onclick: (e) => { e.stopPropagation(); state.expandedGates.delete(p.id); drawMatrix(); },
              }, '收起'));
            }
          } else {
            tagChildren.push(h('button', {
              type: 'button',
              class: 'gate-pill',
              'aria-expanded': 'false',
              title: featList.join(', '),
              onclick: (e) => { e.stopPropagation(); state.expandedGates.add(p.id); drawMatrix(); },
            }, `+${featList.length} gates`));
          }

          const suiteTiles = groupSuites.length
            ? groupSuites.map(([sid, sName]) => {
                const ss = profileSuiteSlice(p, sid, modelKey);
                if (!ss) {
                  return h('div', { class: 'ov-suite empty' },
                    h('span', { class: 'ov-suite-name', title: sName, text: sName }),
                    h('div', { class: 'ov-suite-val' }, dash()),
                    h('span', { class: 'ov-suite-hint', text: '未测该评测集' }));
                }
                const hl = suiteRateHeadline(ss);
                const takeaway = interpretSuiteTakeaway(ss);
                return h('button', {
                  type: 'button',
                  class: 'ov-suite interactive',
                  title: `${sName} · ${takeaway.text}`,
                  onclick: (e) => { e.stopPropagation(); openProfileSlice(p, sid); },
                },
                h('span', { class: 'ov-suite-name', title: sName, text: sName }),
                h('div', { class: 'ov-suite-val' },
                  h('strong', { class: hl.cls, text: hl.main }),
                  h('small', { text: hl.sub })),
                outcomeBar(ss.counts || {}, ss.trials || 0),
                h('span', { class: 'ov-suite-hint' + (takeaway.tone ? ' ' + takeaway.tone : ''), text: takeaway.text }));
              })
            : [(() => {
                const hl = suiteRateHeadline(s);
                const takeaway = interpretSuiteTakeaway(s);
                return h('div', { class: 'ov-suite' + (s.trials == null ? ' empty' : '') },
                  h('span', { class: 'ov-suite-name', text: '有效通过率' }),
                  h('div', { class: 'ov-suite-val' },
                    h('strong', { class: hl.cls, text: hl.main }),
                    h('small', { text: hl.sub || (s.trials == null ? '暂无结果' : '') })),
                  s.trials != null ? outcomeBar(s.counts || {}, s.trials || 0) : null,
                  h('span', { class: 'ov-suite-hint' + (takeaway.tone ? ' ' + takeaway.tone : ''), text: takeaway.text }));
              })()];

          const hasSliceData = s.trials != null;
          const costTitle = hasSliceData && (p.models || []).length <= 1
            ? (costsTooltip(p.costs_by_schedule, 'cost_per_pass') || costsTooltip(p.costs_by_schedule, 'cost_per_task'))
            : null;
          const relCard = interpretSampleReliability(s);
          const costCard = interpretCostEfficiency(s, hasSliceData ? `${groupedItems(p).length} 作业` : '暂无结果');
          const execCard = interpretExecutionEfficiency(s);
          const provCard = interpretProviderHealth(s);
          const nextAction = interpretProfileNextAction(p, s);
          const metricNode = (label, info, title = null) => {
            const clickable = Boolean(info.action);
            return h(clickable ? 'button' : 'div', {
              type: clickable ? 'button' : null,
              class: 'ov-metric' + (clickable ? ' interactive' : ''),
              title: title || info.guide,
              onclick: clickable ? (e) => { e.stopPropagation(); openProfileSlice(p, 'all', info.action); } : null,
            },
            h('span', { class: 'ov-metric-label', text: label }),
            h('span', { class: 'ov-metric-main' + (info.tone ? ' ' + info.tone : ''), text: info.value }),
            h('span', { class: 'ov-metric-sub' + (info.tone && info.tone !== 'pos' ? ' ' + info.tone : ''), text: info.guide }));
          };

          return h('article', {
            class: 'ov-row' + (checked ? ' selected' : ''),
            style: col ? `box-shadow:inset 3px 0 0 ${col}` : null,
            onclick: () => { openProfileSlice(p, 'all'); },
          },
          h('div', { class: 'ov-head' },
            h('div', { class: 'ov-id' },
              h('div', { class: 'ov-check', onclick: (e) => e.stopPropagation() }, box),
              h('div', { class: 'ov-profile-info' },
                h('div', { class: 'ov-profile-head' },
                  col ? h('span', { style: `color:${col}`, text: '★' }) : null,
                  h('a', {
                    class: 'ov-profile-name',
                    href: profileHref(p),
                    text: profileName(p),
                    onclick: (e) => {
                      e.stopPropagation();
                      state.profileSuite = 'all';
                      state.profileModel = modelKey === '__none__' ? 'all' : modelKey;
                      state.taskFilter = 'all';
                      state.taskSort = 'default';
                      state.profileExpanded = false;
                    },
                  }),
                  active ? h('span', { class: 'tag acc' }, h('i', { class: 'live-dot' }), PROFILE_STATUS[p.status] || p.status) : null),
                h('div', { class: 'ov-tags' }, ...tagChildren))),
            h('div', { class: 'ov-metrics' },
              metricNode('数据可信度', relCard),
              metricNode('成本效率', costCard, costTitle),
              metricNode('执行效率', execCard),
              metricNode('服务通道', provCard)),
            h('div', { class: 'ov-actions', onclick: (e) => e.stopPropagation() },
              h('span', { class: 'ov-action-meta', text: active ? progressText(p) : when(p.last_run_at) }),
              h('div', { class: 'ov-actions-wrap' },
                h('button', {
                  type: 'button',
                  class: 'ov-next-cta' + (nextAction.tone ? ' ' + nextAction.tone : ''),
                  onclick: () => { openProfileSlice(p, 'all', nextAction.action); },
                }, nextAction.label),
                canRun && !active ? deleteProfileButton(p) : null))),
          h('div', {
            class: 'ov-suites',
            'data-cols': suiteColsAttr,
            style: `--ov-cols:${Math.max(1, Math.min(groupSuites.length, 6))}`,
          }, ...suiteTiles));
        });

        return h('section', { class: 'ov-model-group', 'data-model': modelKey },
          h('div', { class: 'ov-model-hd' },
            h('div', { class: 'ov-model-title' },
              h('span', { class: 'tag warn', text: '模型切片' }),
              h('strong', { text: modelKey === '__none__' ? '未指定模型' : modelKey }),
              h('span', { class: 'tag', text: `${rows.length} 个 Profile` })),
            h('span', { class: 'muted', style: 'font-size:11.5px', text: groupSuites.length ? `${groupSuites.length} 个评测集 · 成本口径 ${pricing?.label || PRICE_LABELS[state.priceSchedule]}` : `成本口径 ${pricing?.label || PRICE_LABELS[state.priceSchedule]}` })),
          h('div', { class: 'ov-list' }, ...bodyRows));
      }));
    }
    drawMatrix();
    return [schedPanel, concurrencyBar, indexBar, legendStrip, dock, matrixWrap, legacy];
  });
}

// ------------------------------------------------------------ profile
function taskKey(t) { return `${t.suite}\0${t.model || ''}\0${t.task}`; }
function attemptStrip(t, href) {
  if (!t.attempts.length) return h('span', { class: 'muted', text: '等待运行' });
  return h('span', { class: 'attempt-strip' }, t.attempts.map((a) => {
    const title = `第 ${a.attempt_number} 次 · ${STATUS[a.status] || a.status}${a.cause ? ' · ' + a.cause : ''}`;
    const sq = h('i', { class: 'attempt-sq s-' + a.status, title });
    return href ? h('a', { href: href + '/' + encodeURIComponent(a.trial), onclick: (e) => e.stopPropagation(), title, 'aria-label': title }, sq) : sq;
  }));
}

function authoritativePanel(b, groups, showModel) {
  const buckets = new Map();
  for (const { item, group, job, pinned, authoritative } of profileResults(b, groups)) {
    if (job && (job.running || (item.run === job.name && ['pending', 'running'].includes(item.status)))) continue;
    const key = `${item.suite}\0${item.model || ''}`;
    if (!buckets.has(key)) {
      buckets.set(key, {
        suite: item.suite,
        suiteName: item.suite_name || item.suite,
        model: item.model || '',
        entries: [],
      });
    }
    const list = buckets.get(key).entries;
    const run = job?.name || pinned;
    if (!list.some((e) => e.run === run)) {
      list.push({
        run,
        groupLabel: group.label,
        planned: job?.planned,
        rate: job?.summary?.first_pass_rate,
        unavailable: !job,
        authoritative,
      });
    }
  }
  const relevant = [...buckets.values()].filter((bucket) => bucket.entries.length >= 2 || bucket.entries.some((e) => e.authoritative));
  if (!relevant.length) return null;
  const rows = relevant.map((bucket) => {
    const pinned = bucket.entries.find((e) => e.authoritative) || null;
    const optionText = (e) => [
      e.authoritative ? '★ 权威' : null,
      e.groupLabel,
      e.unavailable ? '结果暂不可用' : null,
      e.planned ? `${e.planned} trial` : null,
      e.rate !== null && e.rate !== undefined ? `首次满分 ${pct(e.rate)}` : null,
      e.run,
    ].filter(Boolean).join(' · ');
    const control = b.can_run
      ? h('select', {
        class: 'auth-select',
        'aria-label': `${bucket.suiteName}${bucket.model ? ' ' + bucket.model : ''} 权威评测`,
        onchange: (event) => setAuthoritative(b.id, bucket.suite, bucket.model || null, event.currentTarget.value || null, event.currentTarget),
      },
      h('option', { value: '', selected: !pinned, text: '自动（按最新运行合并）' }),
      ...bucket.entries.map((e) => h('option', { value: e.run, selected: e.authoritative, text: optionText(e) })))
      : (pinned ? h('span', { class: 'tag pos', text: optionText(pinned) }) : h('span', { class: 'muted', text: '自动（按最新运行合并）' }));
    const available = bucket.entries.filter((e) => !e.unavailable);
    const compareRuns = [...available].reverse().map((e) => encodeURIComponent(e.run)).join(',');
    const compareBtn = available.length >= 2
      ? h('a', { class: 'button sm accent', href: `${profileHref(b)}/compare/${compareRuns}`, text: `对比作业 (${available.length}) →` })
      : h('span', { class: 'faint', text: available.length ? '仅 1 份结果' : '暂无结果' });
    return h('tr', {},
      h('td', {}, h('strong', { text: bucket.suiteName }), pinned ? h('span', { class: 'tag pos', style: 'margin-left:6px', text: '已指定权威' }) : null),
      showModel ? h('td', { class: 'mono muted', text: bucket.model || '—' }) : null,
      h('td', {}, control),
      h('td', { class: 'num' }, compareBtn));
  });
  const heads = ['评测集', ...(showModel ? ['模型'] : []), '权威数据来源', '作业对比'];
  return panel('评测权威与作业对比', '按评测维度选定权威结果；统计卡片、任务列表、对比默认项与榜单均以此为准',
    h('div', { class: 'table-scroll' }, h('table', { class: 'auth-table' },
      h('thead', {}, h('tr', {}, heads.map((t, i) => h('th', { class: i === heads.length - 1 ? 'num' : null, text: t })))),
      h('tbody', {}, rows))));
}

function profileSubnav(b, activeTab, groups) {
  const active = profileActive(b);
  const runningAllowed = !b.schedule_status || b.schedule_status.running_allowed;
  const taskCount = (b.tasks || []).length;
  return h('nav', { class: 'profile-subnav', 'aria-label': 'Profile 视图导航' },
    h('div', { class: 'profile-subnav-tabs' },
      h('a', {
        class: 'profile-subnav-tab',
        href: profileHref(b),
        'aria-current': activeTab === 'overview' ? 'page' : null,
      }, '聚合数据'),
      h('a', {
        class: 'profile-subnav-tab',
        href: profileJobsHref(b),
        'aria-current': activeTab === 'jobs' ? 'page' : null,
      },
        active && runningAllowed ? h('i', { class: 'live-dot' }) : null,
        '作业与逐任务',
        h('span', { class: 'subnav-count mono', text: `${groups.length} 作业 · ${taskCount} 题` }))),
    h('div', { class: 'profile-subnav-actions' },
      active ? h('span', { class: runningAllowed ? 'tag acc' : 'tag warn' },
        runningAllowed ? h('i', { class: 'live-dot' }) : null,
        profileStatusLabel(b, b.schedule_status)) : null,
      activeTab === 'overview'
        ? h('a', { class: 'button sm', href: profileJobsHref(b), text: '查看作业与逐任务 →' })
        : h('a', { class: 'button sm', href: profileHref(b), text: '← 返回聚合数据' }),
      activeTab === 'overview' && b.can_run
        ? h('button', { type: 'button', class: 'button primary sm', onclick: () => createProfileJob(b) }, '创建作业')
        : null));
}

function profileScopeContext(b) {
  const suitesPresent = [...new Map((b.tasks || []).map((t) => [t.suite, t.suite_name || t.suite]))];
  const modelsPresent = [...new Set((b.tasks || []).map((t) => t.model).filter(Boolean))];
  const authCount = Object.values(b.authoritative || {}).reduce((n, models) => n + Object.keys(models).length, 0);
  const groups = groupedItems(b);
  const suiteCounts = new Map();
  for (const t of b.tasks || []) suiteCounts.set(t.suite, (suiteCounts.get(t.suite) || 0) + 1);

  const resolve = (redraw) => {
    if (state.profileSuite && !suitesPresent.some(([sid]) => sid === state.profileSuite)) state.profileSuite = 'all';
    if (state.profileModel && !modelsPresent.includes(state.profileModel)) state.profileModel = 'all';

    const scopedTasks = (b.tasks || [])
      .filter((t) => (state.profileSuite || 'all') === 'all' || t.suite === state.profileSuite)
      .filter((t) => (state.profileModel || 'all') === 'all' || t.model === state.profileModel);
    const scopedCounts = Object.fromEntries(ORDER.map((k) => [k, 0]));
    for (const t of scopedTasks) if (t.first_status && t.first_status in scopedCounts) scopedCounts[t.first_status] += 1;
    const scopeLabel = [
      state.profileSuite === 'all' ? '全部评测集' : (suitesPresent.find(([sid]) => sid === state.profileSuite)?.[1] || state.profileSuite),
      state.profileModel === 'all' ? null : state.profileModel,
    ].filter(Boolean).join(' · ');

    const scopedSummary = (() => {
      const sid = state.profileSuite || 'all';
      const mid = state.profileModel || 'all';
      if (sid !== 'all') {
        const entry = (b.by_suite || []).find((e) => e.suite === sid);
        if (!entry) return {};
        if (mid === 'all') return entry.summary || {};
        if (Array.isArray(entry.by_model)) return entry.by_model.find((m) => m.model === mid)?.summary || {};
        return (b.models || []).length === 1 && b.models[0] === mid ? (entry.summary || {}) : {};
      }
      if (mid !== 'all') {
        if (Array.isArray(b.by_model)) return b.by_model.find((m) => m.model === mid)?.summary || {};
        return (b.models || []).length === 1 && b.models[0] === mid ? (b.summary || {}) : {};
      }
      return b.summary || {};
    })();

    const chips = suitesPresent.length > 1 ? h('div', { class: 'chips', role: 'group', 'aria-label': '按评测集筛选' },
      [['all', '全部', (b.tasks || []).length], ...suitesPresent.map(([sid, name]) => [sid, name, suiteCounts.get(sid) || 0])].map(([sid, name, cnt]) =>
        h('button', { type: 'button', class: 'chip', 'aria-pressed': String((state.profileSuite || 'all') === sid),
          onclick: () => { state.profileSuite = sid; redraw(); } }, name, ' ', h('span', { class: 'mono faint', text: String(cnt) })))) : null;
    const modelChips = modelsPresent.length > 1 ? h('div', { class: 'chips', role: 'group', 'aria-label': '按模型筛选' },
      [['all', '全部模型'], ...modelsPresent.map((x) => [x, x])].map(([mid, name]) => h('button', { type: 'button', class: 'chip', 'aria-pressed': String((state.profileModel || 'all') === mid),
        onclick: () => { state.profileModel = mid; redraw(); } }, name))) : null;

    return { scopedTasks, scopedCounts, scopeLabel, scopedSummary, chips, modelChips };
  };

  return { suitesPresent, modelsPresent, authCount, groups, resolve };
}

function normalizedToolStats(summary) {
  const byName = summary?.tool_stats_by_name;
  if (byName && typeof byName === 'object' && Object.keys(byName).length) {
    const rows = Object.entries(byName)
      .filter(([, st]) => st && (st.calls || 0) > 0)
      .map(([name, st]) => ({
        name,
        calls: st.calls || 0,
        errors: st.errors || 0,
        usage_errors: st.usage_errors || 0,
        command_exit_errors: st.command_exit_errors || 0,
      }))
      .sort((a, c) => c.calls - a.calls || c.errors - a.errors || a.name.localeCompare(c.name));
    return { rows, complete: true };
  }
  const top = summary?.tool_error_top;
  if (Array.isArray(top) && top.length) {
    const rows = top
      .filter((st) => st && (st.calls || 0) > 0)
      .map((st) => ({
        name: st.name,
        calls: st.calls || 0,
        errors: st.errors || 0,
        usage_errors: st.usage_errors || 0,
        command_exit_errors: st.command_exit_errors || 0,
      }))
      .sort((a, c) => c.calls - a.calls || c.errors - a.errors || a.name.localeCompare(c.name));
    return { rows, complete: false };
  }
  return { rows: [], complete: true };
}

function cacheAndTokenPanel(summary, scopeLabel, b) {
  const s = summary || {};
  const inputTokens = s.input_tokens;
  const cacheTokens = s.cache_tokens;
  const cacheRate = s.cache_hit_rate ?? (inputTokens > 0 && cacheTokens != null ? cacheTokens / inputTokens : null);
  const hasCache = cacheRate != null;
  const clampedRate = hasCache ? Math.max(0, Math.min(1, cacheRate)) : null;
  const uncachedTokens = inputTokens != null && cacheTokens != null ? Math.max(0, inputTokens - cacheTokens) : null;
  const tokensPerTask = s.tokens_per_task ?? (s.token_trials > 0 && s.total_tokens != null ? s.total_tokens / s.token_trials : null);
  const cacheTone = !hasCache ? null : cacheRate >= 0.7 ? 'pos' : cacheRate >= 0.4 ? null : 'warn';
  const cacheGuide = !hasCache
    ? '当前切片暂无 Prompt 缓存指标'
    : cacheRate >= 0.7
      ? '前缀稳定，缓存复用良好'
      : cacheRate >= 0.4
        ? '缓存命中中等，可排查系统提示或工具定义变动'
        : '缓存命中偏低，建议检查上下文前缀是否频繁变化';

  const cacheBlock = h('div', { class: 'agg-cache-hero' },
    h('div', { class: 'agg-cache-head' },
      h('div', {},
        h('span', { class: 'agg-label', text: 'Prompt 缓存命中率' }),
        h('strong', { class: 'agg-big-num' + (cacheTone ? ' ' + cacheTone : ''), text: hasCache ? pct(cacheRate) : (s.trials == null ? '—' : '未采集') })),
      h('div', { class: 'agg-cache-meta' },
        h('span', { class: 'muted', text: cacheGuide }),
        (inputTokens != null || s.output_tokens != null)
          ? h('span', { class: 'mono muted', text: [
              inputTokens != null ? `缓存 ${compact(cacheTokens)} / 总输入 ${compact(inputTokens)}` : null,
              s.output_tokens != null ? `输出 ${compact(s.output_tokens)}` : null,
            ].filter(Boolean).join(' · ') })
          : null)),
    hasCache ? h('div', { class: 'cache-bar', role: 'img', 'aria-label': `Prompt 缓存命中率 ${pct(cacheRate)}` },
      clampedRate > 0 ? h('span', { class: 'cache-hit', width: (clampedRate * 100) + '%', title: `缓存命中 ${compact(cacheTokens)}（${pct(cacheRate)}）` }) : null,
      clampedRate < 1 ? h('span', { class: 'cache-miss', width: ((1 - clampedRate) * 100) + '%', title: `非缓存输入 ${compact(uncachedTokens)}（${pct(1 - clampedRate)}）` }) : null) : null,
    hasCache ? h('div', { class: 'legend keys' },
      h('span', { class: 'key' }, h('i', { class: 'cache-hit' }), `缓存命中 ${compact(cacheTokens)} · ${pct(cacheRate)}`),
      h('span', { class: 'key' }, h('i', { class: 'cache-miss' }), `非缓存输入 ${compact(uncachedTokens)} · ${pct(1 - clampedRate)}`)) : null);

  const kvGrid = h('div', { class: 'kv-grid' },
    h('div', { class: 'kv-box' }, h('span', { text: '任务总 Token' }), h('strong', { text: compact(s.total_tokens) })),
    h('div', { class: 'kv-box' }, h('span', { text: '单题均值 Token' }), h('strong', { text: compact(tokensPerTask) })),
    h('div', { class: 'kv-box' }, h('span', { text: '初始输入均值' }), h('strong', { text: compact(s.initial_input_tokens_mean) })),
    h('div', { class: 'kv-box' }, h('span', { text: `估算总成本（${b.pricing?.label || PRICE_LABELS[state.priceSchedule]}）` }), h('strong', { text: usd(s.cost_usd) })),
    h('div', { class: 'kv-box' }, h('span', { text: '每题成本' }), h('strong', { text: usd(s.cost_per_task) })),
    h('div', { class: 'kv-box' }, h('span', { text: '未通过成本占比' }),
      h('strong', { class: s.non_pass_cost_share != null ? (s.non_pass_cost_share >= 0.6 ? 'neg' : s.non_pass_cost_share >= 0.4 ? 'warn' : null) : null, text: pct(s.non_pass_cost_share) })));

  const comp = s.initial_composition_mean;
  const compBlock = comp ? h('div', { class: 'agg-subblock' },
    h('div', { class: 'agg-subhead' },
      h('strong', { text: '初始上下文窗口组成' }),
      h('span', { class: 'muted mono', text: `首轮均值 ${compact(partsTotal(comp))}` })),
    stackBar(compositionSegments(comp)),
    h('div', { class: 'legend keys' }, PARTS.map(([k, l]) => h('span', { class: 'key' }, h('i', { class: 'c-' + k }),
      `${l} ${compact(comp[k])} · ${pct((comp[k] || 0) / Math.max(1, partsTotal(comp)))}`)))) : null;

  const card = panel('缓存命中与 Token / 成本', scopeLabel,
    h('div', { class: 'panel-body agg-panel-body' }, cacheBlock, kvGrid, compBlock));
  card.classList.toggle('profile-cache-panel', true);
  return card;
}

function toolUsagePanel(summary, scopeLabel, redraw) {
  const s = summary || {};
  const { rows, complete } = normalizedToolStats(s);
  const summedCalls = rows.reduce((acc, r) => acc + r.calls, 0);
  const totalCalls = s.tool_exec_total ?? s.trajectory_tool_calls ?? summedCalls;
  const totalForShare = Math.max(1, summedCalls || totalCalls || 1);
  const maxCalls = Math.max(1, ...rows.map((r) => r.calls));
  const execCollected = (s.tool_exec_total || 0) > 0;
  const trajCollected = (s.trajectory_tool_calls || 0) > 0;

  const kvGrid = h('div', { class: 'kv-grid' },
    h('div', { class: 'kv-box' }, h('span', { text: '总工具调用' }), h('strong', { text: totalCalls > 0 || s.trials != null ? int(totalCalls) : '—' })),
    h('div', { class: 'kv-box' }, h('span', { text: '工具执行成功率' }),
      h('strong', { class: execCollected && s.tool_success_rate != null ? (s.tool_success_rate < 0.75 ? 'neg' : s.tool_success_rate < 0.9 ? 'warn' : 'pos') : null,
        text: execCollected ? pct(s.tool_success_rate) : (s.trials == null ? '—' : '未采集') })),
    h('div', { class: 'kv-box' }, h('span', { text: '参数准确度' }),
      h('strong', { class: execCollected && (s.tool_usage_errors || 0) > 0 ? 'warn' : null,
        text: execCollected ? pct(s.tool_accuracy_rate) : (s.trials == null ? '—' : '未采集') })),
    h('div', { class: 'kv-box' }, h('span', { text: '冗余重复调用率' }),
      h('strong', { class: trajCollected && (s.redundant_tool_call_rate ?? 0) >= 0.15 ? 'warn' : null,
        text: trajCollected ? pct(s.redundant_tool_call_rate) : (s.trials == null ? '—' : '未采集') })),
    h('div', { class: 'kv-box' }, h('span', { text: '单步恢复 / 错后通过' }),
      h('strong', { text: `${s.tool_error_recovery_rate != null ? pct(s.tool_error_recovery_rate) : '—'} / ${s.error_to_pass_rate != null ? pct(s.error_to_pass_rate) : '—'}` })),
    h('div', { class: 'kv-box' }, h('span', { text: '通过调用 P50 / P95' }),
      h('strong', { text: s.tool_calls_per_pass_p50 != null ? `${fixed(s.tool_calls_per_pass_p50)} / ${fixed(s.tool_calls_per_pass_p95)}` : fixed(s.tool_calls_per_pass) })));

  const LIMIT = 10;
  const visibleRows = state.profileToolsExpanded ? rows : rows.slice(0, LIMIT);
  const toolTable = rows.length
    ? h('div', { class: 'agg-subblock' },
        h('div', { class: 'agg-subhead' },
          h('strong', { text: complete ? `各工具调用分布（共 ${rows.length} 种）` : `报错工具分布（${rows.length} 种）` }),
          h('span', { class: 'muted', text: complete ? '按调用次数降序 · 蓝为成功，红为误用，黄为命令退出' : '仅含报错工具明细' })),
        h('div', { class: 'table-scroll' }, h('table', { class: 'tool-usage-table' },
          h('thead', {}, h('tr', {},
            h('th', { text: '工具' }),
            h('th', { text: '调用分布' }),
            h('th', { class: 'num', text: '调用次数' }),
            h('th', { class: 'num', text: '成功率' }),
            h('th', { class: 'num', text: '报错明细' }))),
          h('tbody', {}, visibleRows.map((item) => {
            const okCount = Math.max(0, item.calls - item.errors);
            const okRate = okCount / Math.max(1, item.calls);
            const barScale = (100 * item.calls) / maxCalls;
            const okW = barScale * (okCount / item.calls);
            const usageW = barScale * ((item.usage_errors || 0) / item.calls);
            const cmdW = Math.max(0, barScale - okW - usageW);
            const errDetail = item.errors > 0
              ? `${int(item.errors)} 错` + ((item.usage_errors || item.command_exit_errors)
                  ? `（误用 ${int(item.usage_errors || 0)} · 退出 ${int(item.command_exit_errors || 0)}）`
                  : '')
              : '0';
            return h('tr', {},
              h('td', { class: 'mono', text: item.name }),
              h('td', { class: 'tool-bar-cell' },
                h('div', { class: 'tool-dist-bar', title: `${item.name}：调用 ${int(item.calls)}（${pct(item.calls / totalForShare, 1)}），成功 ${int(okCount)}，报错 ${int(item.errors)}` },
                  okW > 0 ? h('span', { class: 't-ok', width: okW + '%' }) : null,
                  usageW > 0 ? h('span', { class: 'u-err', width: usageW + '%' }) : null,
                  cmdW > 0 ? h('span', { class: 'c-err', width: cmdW + '%' }) : null)),
              h('td', { class: 'num mono' }, int(item.calls), h('span', { class: 'muted', text: ` (${pct(item.calls / totalForShare, 1)})` })),
              h('td', { class: 'num mono ' + (okRate < 0.7 ? 'neg' : okRate < 0.9 ? 'warn' : 'pos'), text: pct(okRate, 1) }),
              h('td', { class: 'num mono ' + (item.usage_errors > 0 ? 'neg' : item.errors > 0 ? 'warn' : 'muted'), text: errDetail }));
          })))),
        rows.length > LIMIT ? h('div', { class: 'agg-table-more' },
          h('button', { type: 'button', class: 'button sm', onclick: () => { state.profileToolsExpanded = !state.profileToolsExpanded; redraw(); } },
            state.profileToolsExpanded ? '收起到前 10 个工具' : `展开全部 ${rows.length} 个工具`)) : null)
    : h('div', { class: 'muted', style: 'font-size:12px', text: '当前切片暂无轨迹工具明细。' });

  const subParts = [
    scopeLabel,
    rows.length ? `${rows.length} 种工具` : null,
    execCollected && (s.tool_exec_errors || 0) > 0 ? `${int(s.tool_exec_errors)} 次报错` : null,
  ].filter(Boolean).join(' · ');

  return panel('工具使用情况', subParts,
    h('div', { class: 'panel-body agg-panel-body' }, kvGrid, toolTable));
}

function profileSettingsPanel(b, redraw) {
  const nameInput = h('input', { type: 'text', maxlength: 80, value: b.name || '', placeholder: b.default_name || b.id, 'aria-label': 'Profile名称' });
  const renameFeedback = h('span', { class: 'muted', role: 'status' });
  const closeRename = () => { state.editing = false; renameForm.hidden = true; nameRow.hidden = false; };
  const renameForm = h('form', { class: 'rename', hidden: true },
    nameInput, h('button', { type: 'submit', class: 'button primary' }, '保存'),
    h('button', { type: 'button', class: 'button', onclick: closeRename }, '取消'), renameFeedback);
  renameForm.addEventListener('keydown', (event) => { if (event.key === 'Escape') closeRename(); });
  renameForm.addEventListener('submit', async (event) => {
    event.preventDefault();
    renameFeedback.textContent = '正在保存…';
    try { await api('/api/profile/rename', { id: b.id, name: nameInput.value }); render(); }
    catch (error) { renameFeedback.textContent = error.message; }
  });
  const nameRow = h('span', { class: 'rename' }, h('span', { text: b.name || '未命名（按版本和高级功能命名）' }),
    b.can_run ? h('button', { type: 'button', class: 'button sm', onclick: () => {
      state.editing = true; nameRow.hidden = true; renameForm.hidden = false; nameInput.focus(); nameInput.select();
    } }, '重命名') : null);
  const m = b.metacodes || {};
  const details = h('details', {
    class: 'panel profile-settings-panel',
    open: state.profileExpanded ? true : null,
    ontoggle: (event) => { state.profileExpanded = Boolean(event.currentTarget.open); },
  },
    h('summary', { class: 'panel-heading profile-settings-summary' },
      h('h2', {}, 'Profile 设置与冻结信息',
        h('small', { text: [
          b.concurrency_setting ? '全局' + concurrencyText(b.concurrency_setting.concurrency, b.concurrency_setting.auto_concurrency) : null,
          `自动重跑：${(b.global_auto_rerun || b.auto_rerun_invalid) ? '开' : '关'}`,
          versionLabel(b) || null,
        ].filter(Boolean).join(' · ') }))),
    h('div', { class: 'panel-body' },
      h('dl', { class: 'kv' },
        h('dt', { text: '名称' }), h('dd', {}, nameRow, renameForm),
        h('dt', { text: '全局并发数' }), h('dd', {}, concurrencyControl(b.concurrency_setting, b.can_run, redraw)),
        h('dt', { text: '自动重跑' }), h('dd', {}, b.global_auto_rerun ? '全局已开启' : autoRerunControl(b.auto_rerun_invalid, b.can_run, b.id)),
        h('dt', { text: '编号' }), h('dd', { class: 'mono', text: b.id }),
        ...(b.harness ? [
          h('dt', { text: 'Harness' }), h('dd', {}, h('b', { class: 'mono', text: b.harness.label }),
            h('span', { class: 'muted', text: ' · Harbor 内置 agent，按版本和 agent 设置冻结' })),
          h('dt', { text: 'Agent 设置' }), h('dd', { class: 'mono', text: harnessSettingsText(b.harness) })] : [
          h('dt', { text: 'metacodes 版本' }), h('dd', {}, h('b', { class: 'mono', text: m.label || '—' }), m.release ? h('span', { class: 'muted', text: ' · 发行包 ' + m.release }) : null),
          h('dt', { text: '冻结' }), h('dd', { class: 'mono', text: m.digest ? `内容摘要 ${m.digest}${m.commit ? ' · commit ' + m.commit : ''}` : '—' }),
          h('dt', { text: '二进制 SHA-256' }), h('dd', { class: 'mono', text: m.binary_sha256 || '—' }),
          h('dt', { text: '冻结副本' }), h('dd', { class: 'mono', text: m.bundle || '—' })]),
        h('dt', { text: '高级功能' }), h('dd', { class: 'mono', text: featuresText(b) }),
        h('dt', { text: '模型' }), h('dd', { text: (b.models || []).join('、') || '—' }),
        h('dt', { text: '时间' }), h('dd', { text: `创建 ${when(b.created_at)} · 最近运行 ${when(b.last_run_at)}` })),
      b.can_run ? h('div', { class: 'row-actions', style: 'margin-top:14px;padding-top:12px;border-top:1px solid var(--rule)' }, profileActions(b)) : null));
  return details;
}

async function renderProfile(id) {
  navCurrent('overview');
  const b = await api(withPrice('/api/profile?id=' + encodeURIComponent(id)));
  if (state.profileId !== b.id) {
    state.profileId = b.id;
    state.profileToolsExpanded = false;
    state.taskSearch = '';
    state.selectedTaskKey = null;
    state.drawerClosed = false;
  }
  state.live = profileActive(b);
  state.watchChanges = Boolean(b.schedule_status);
  $('#title').textContent = profileName(b);
  crumbs([{ text: 'Profiles', href: '#/' }, { text: (versionLabel(b) || '—') + (b.features?.length ? ' · ' + b.features.join(', ') : '') }]);

  const ctx = profileScopeContext(b);
  const { suitesPresent, authCount, groups } = ctx;

  return localView((redraw, root) => {
    const { scopedTasks, scopedCounts, scopeLabel, scopedSummary, chips, modelChips } = ctx.resolve(redraw);

    const visibleSuites = (b.by_suite || [])
      .filter((entry) => (state.profileSuite || 'all') === 'all' || entry.suite === state.profileSuite)
      .map((entry) => ({
        ...entry,
        score: profileSuiteSlice(b, entry.suite, state.profileModel) || {},
      }));

    const openJobsWithFilter = (filterKey, sortKey = 'default') => {
      const next = profileJobsHref(b);
      state.taskFilter = filterKey || 'all';
      state.taskSort = sortKey || 'default';
      state.taskSearch = '';
      state.pendingScroll = { hash: next, selector: '.profile-jobs-filter', block: 'start' };
      location.hash = next;
    };
    const statusPills = h('div', { class: 'stat-pills', role: 'group', 'aria-label': '按首次结局进入逐任务' },
      h('button', { type: 'button', class: 'stat-pill', title: '前往作业与逐任务页面查看全部题目',
        onclick: () => openJobsWithFilter('all') }, '全部 ', h('b', { text: String(scopedTasks.length) })),
      ...ORDER.filter((k) => scopedCounts[k] > 0).map((k) =>
        h('button', { type: 'button', class: 'stat-pill', title: `前往作业与逐任务页面筛选「${STATUS[k]}」题目`,
          onclick: () => openJobsWithFilter(k) },
          h('i', { class: 'dot s-' + k }), STATUS[k] + ' ', h('b', { text: String(scopedCounts[k]) }))));

    const heroHl = suiteRateHeadline(scopedSummary);
    const wasteRatio = scopedSummary.non_pass_cost_share;
    const wasteCls = wasteRatio != null ? (wasteRatio >= 0.6 ? 'neg' : wasteRatio >= 0.4 ? 'warn' : null) : null;
    const topTool = (scopedSummary.tool_error_top || [])[0];
    const passAtScoped = isMultiAttempt(scopedSummary) ? stabilityValues(scopedSummary, 'pass_at_k') : null;
    const passPowScoped = isMultiAttempt(scopedSummary) ? stabilityValues(scopedSummary, 'pass_pow_k') : null;
    const relInterp = interpretSampleReliability(scopedSummary);
    const costInterp = interpretCostEfficiency(scopedSummary, '暂无结果 · 等待完成');
    const execInterp = interpretExecutionEfficiency(scopedSummary, Boolean(topTool));
    const applyProfileAction = (act) => {
      if (!act) return;
      if (act.filter || act.sort) {
        openJobsWithFilter(act.filter || 'all', act.sort || 'default');
        return;
      }
      if (act.focus === 'cache') {
        const cacheEl = root.querySelector?.('.profile-cache-panel')
          || (typeof document !== 'undefined' ? document.querySelector('.profile-cache-panel') : null);
        scrollToElement(cacheEl, 'start');
        return;
      }
      if (act.expanded) {
        state.profileExpanded = true;
        redraw();
        const settingsEl = root.querySelector?.('.profile-settings-panel')
          || (typeof document !== 'undefined' ? document.querySelector('.profile-settings-panel') : null);
        scrollToElement(settingsEl, 'nearest');
      }
    };
    const ribbonKpi = (label, value, sub, opts = {}) => {
      const clickable = Boolean(opts.action);
      return h(clickable ? 'button' : 'div', {
        type: clickable ? 'button' : null,
        class: 'ribbon-kpi' + (opts.hero ? ' hero' : '') + (clickable ? ' clickable' : ''),
        title: opts.title || opts.guide || null,
        onclick: clickable ? () => applyProfileAction(opts.action) : null,
      },
      h('span', { text: label }),
      h('strong', { class: opts.valCls || null, text: value }),
      sub ? h('small', { text: sub }) : null,
      opts.guide ? h('span', { class: 'ribbon-guide' + (opts.guideTone ? ' ' + opts.guideTone : ''), text: opts.guide }) : null);
    };

    const heroGuide = (() => {
      if (scopedSummary.trials == null) return { guide: '暂无该切片样本 → 等待或创建作业', tone: null, action: null };
      if (hasSafetyMetrics(scopedSummary) && (scopedSummary.safety.asr ?? 0) > 0) {
        return { guide: '存在安全失守 → 优先排查越权轨迹', tone: 'neg', action: null };
      }
      if ((scopedSummary.counts?.invalid || 0) > 0 && invalidRate(scopedSummary) >= 0.15) {
        return { guide: '无效样本过多导致分数失真 → 先筛无效题重跑', tone: 'neg', action: { filter: 'invalid' } };
      }
      const failCnt = scopedSummary.counts?.fail || 0;
      const toutCnt = scopedSummary.counts?.timeout || 0;
      if (failCnt > 0 || toutCnt > 0) {
        const focus = toutCnt > failCnt ? 'timeout' : 'fail';
        return {
          guide: focus === 'timeout' ? '数据有效 → 点此筛超时题定位卡死' : '数据有效 → 点此筛失败题看能力短板',
          tone: null,
          action: { filter: focus },
        };
      }
      if ((scopedSummary.counts?.partial || 0) > 0) {
        return { guide: '均未失败但有扣分 → 点此查部分分题', tone: null, action: { filter: 'partial' } };
      }
      if ((scopedSummary.valid ?? scopedSummary.first_valid ?? 0) > 0) {
        return { guide: '全通过且无污染 → 可直接作基线对比', tone: 'pos', action: null };
      }
      return { guide: '尚无已判分样本 → 等待作业完成', tone: null, action: null };
    })();

    const stabilityGuide = (() => {
      if (!passAtScoped || !passPowScoped) return null;
      const atRaw = scopedSummary.pass_at_k?.[passAtScoped.primary];
      const powRaw = scopedSummary.pass_pow_k?.[passPowScoped.primary];
      const gap = (atRaw != null && powRaw != null) ? atRaw - powRaw : null;
      if (gap != null && gap >= 0.25) return { guide: '波动大（偶发能过难复现）→ 点此查失败轨迹分叉', tone: 'warn', action: (scopedSummary.counts?.fail || 0) > 0 ? { filter: 'fail' } : null };
      if (gap != null && gap >= 0.1) return { guide: '略有抖动 → 关注需重试才通过的题', tone: null, action: null };
      return { guide: '多次运行稳定 → 分数可复现对比', tone: 'pos', action: null };
    })();

    const agentRibbonKpis = [
      ribbonKpi(
        hasPartialCredit(scopedSummary) ? '均分（部分分评测）' : '有效通过率',
        heroHl.main,
        [
          heroHl.sub,
          scopedSummary.pass_rate_ci95 ? `95% CI ${ciText(scopedSummary.pass_rate_ci95)}` : null,
          isMultiAttempt(scopedSummary) ? `至少通过 ${pct(scopedSummary.solved_rate)}` : null,
        ].filter(Boolean).join(' · '),
        {
          hero: true,
          valCls: heroGuide.tone === 'neg' ? 'warn' : (hasPartialCredit(scopedSummary) ? null : undefined),
          guide: heroGuide.guide,
          guideTone: heroGuide.tone,
          action: heroGuide.action,
        },
      ),
      ribbonKpi(
        `每次通过成本（${b.pricing?.label || PRICE_LABELS[state.priceSchedule]}）`,
        usd(scopedSummary.cost_per_pass ?? scopedSummary.cost_per_task),
        [
          wasteRatio != null ? `未通过浪费 ${pct(wasteRatio)}` : null,
          scopedSummary.cost_per_task != null ? `每题 ${usd(scopedSummary.cost_per_task)}` : null,
        ].filter(Boolean).join(' · '),
        {
          valCls: wasteCls,
          guide: costInterp.guide,
          guideTone: costInterp.tone,
          action: costInterp.action,
          title: (state.profileSuite || 'all') === 'all' && ((state.profileModel || 'all') === 'all' || (b.models || []).length <= 1)
            ? (costsTooltip(b.costs_by_schedule, 'cost_per_pass') || costsTooltip(b.costs_by_schedule, 'cost_per_task'))
            : null,
        },
      ),
      scopedSummary.turns_per_pass_p50 != null
        ? ribbonKpi(
            '通过轮数 P50 / P95',
            `${fixed(scopedSummary.turns_per_pass_p50)} / ${fixed(scopedSummary.turns_per_pass_p95)}`,
            `缓存命中 ${pct(scopedSummary.cache_hit_rate)} · 初始 ${compact(scopedSummary.initial_input_tokens_mean)}`,
            { guide: execInterp.guide, guideTone: execInterp.tone, action: execInterp.action },
          )
        : ribbonKpi(
            '初始 Token · 缓存命中',
            compact(scopedSummary.initial_input_tokens_mean),
            `缓存命中 ${pct(scopedSummary.cache_hit_rate)}`,
            { guide: execInterp.guide, guideTone: execInterp.tone, action: execInterp.action },
          ),
      topTool
        ? ribbonKpi(
            '工具误用热点',
            `${topTool.name} ${pct(topTool.error_rate, 1)}`,
            [
              scopedSummary.error_to_pass_rate != null ? `错后通过 ${pct(scopedSummary.error_to_pass_rate)}` : null,
              scopedSummary.redundant_tool_call_rate != null ? `冗余 ${pct(scopedSummary.redundant_tool_call_rate)}` : null,
            ].filter(Boolean).join(' · ') || `误用 ${int(topTool.usage_errors || 0)} / 退出 ${int(topTool.command_exit_errors || 0)}`,
            {
              valCls: topTool.usage_errors > 0 || topTool.error_rate >= 0.2 ? 'neg' : 'warn',
              guide: topTool.usage_errors > 0
                ? '参数/Schema 误用 → 优先修工具定义，点此看失败题'
                : '命令报错集中 → 点此筛失败题看为何未恢复',
              guideTone: topTool.usage_errors > 0 ? 'neg' : 'warn',
              action: (scopedSummary.counts?.fail || 0) > 0 ? { filter: 'fail' } : null,
            },
          )
        : passAtScoped
          ? ribbonKpi(
              `稳定性 pass@${passAtScoped.primary} / pass^${passPowScoped.primary}`,
              `${passAtScoped.main} / ${passPowScoped.main}`,
              `${int(scopedSummary.multi_attempt_tasks || 0)} 道多次尝试题`,
              { guide: stabilityGuide?.guide, guideTone: stabilityGuide?.tone, action: stabilityGuide?.action },
            )
          : ribbonKpi(
              '无效样本',
              `${int(scopedSummary.counts?.invalid || 0)} / ${int(scopedSummary.trials || 0)}`,
              `无效占比 ${pct(invalidRate(scopedSummary))}`,
              {
                valCls: invalidRate(scopedSummary) >= 0.2 ? 'neg' : invalidRate(scopedSummary) >= 0.1 ? 'warn' : null,
                guide: relInterp.guide,
                guideTone: relInterp.tone,
                action: relInterp.action,
              },
            ),
    ];

    const provTtftP50 = scopedSummary.ttft_p50_ms ?? scopedSummary.ttft_ms;
    const provTtftP95 = scopedSummary.ttft_p95_ms;
    const provTtftVal = provTtftP50 == null && provTtftP95 == null
      ? '未采集'
      : `${ttft(provTtftP50)} / ${ttft(provTtftP95)}`;
    const provTtftCls = (provTtftP95 ?? 0) >= 8000 ? 'warn' : null;
    const provErrCls = (scopedSummary.request_service_error_rate ?? 0) >= 0.05 ? 'neg' : null;
    const tpsGuide = scopedSummary.trials == null
      ? { guide: '暂无请求数据', tone: null, action: null }
      : scopedSummary.tps == null
        ? { guide: '未采集流式速率 → 无法判断是否模型限速', tone: null, action: null }
        : scopedSummary.tps < 20
          ? { guide: '生成偏慢易超时 → 点此展开调大限时或换源', tone: 'warn', action: { expanded: true } }
          : { guide: '吞吐正常 → 超时优先排查 Agent 循环', tone: 'pos', action: null };
    const ttftGuide = scopedSummary.trials == null
      ? { guide: '暂无请求数据', tone: null, action: null }
      : (provTtftP50 == null && provTtftP95 == null)
        ? { guide: '未采集首字延迟 → 无法排除排队拥堵', tone: null, action: null }
        : (provTtftP95 ?? 0) >= 8000
          ? { guide: '首字排队偏慢 → 点此展开降低并发', tone: (provTtftP95 ?? 0) >= 15000 ? 'neg' : 'warn', action: { expanded: true } }
          : { guide: '响应平稳 → 当前并发水位合适', tone: 'pos', action: null };
    const provErrGuide = scopedSummary.trials == null
      ? { guide: '暂无请求数据', tone: null, action: null }
      : ((scopedSummary.request_service_error_rate ?? 0) >= 0.05 || (scopedSummary.provider_invalid_trials || 0) > 0)
        ? {
            guide: '服务商波动污染 → 勿怪 Agent，换源重跑无效题',
            tone: 'neg',
            action: (scopedSummary.counts?.invalid || 0) > 0 ? { filter: 'invalid' } : { expanded: true },
          }
        : scopedSummary.request_service_error_rate == null
          ? { guide: '未采集错误率 → 结合总无效样本排查', tone: null, action: null }
          : { guide: '通道稳定 → 失败可直接归因 Agent 能力', tone: 'pos', action: null };
    const providerRibbonKpis = [
      ribbonKpi('生成 TPS', tps(scopedSummary.tps), `${int(scopedSummary.profiled_requests || 0)}/${int(scopedSummary.requests || 0)} 完整请求`,
        { guide: tpsGuide.guide, guideTone: tpsGuide.tone, action: tpsGuide.action }),
      ribbonKpi('TTFT P50 / P95', provTtftVal, `均值 ${ttft(scopedSummary.ttft_ms)}`,
        { valCls: provTtftCls, guide: ttftGuide.guide, guideTone: ttftGuide.tone, action: ttftGuide.action }),
      ribbonKpi(
        '服务错误 · Provider 无效',
        scopedSummary.request_service_error_rate != null ? pct(scopedSummary.request_service_error_rate, 1) : `${int(scopedSummary.provider_invalid_trials || 0)} 次`,
        `Provider 无效 ${int(scopedSummary.provider_invalid_trials || 0)} / 共 ${int(scopedSummary.counts?.invalid || 0)}`,
        { valCls: provErrCls, guide: provErrGuide.guide, guideTone: provErrGuide.tone, action: provErrGuide.action },
      ),
    ];

    const anomalies = computeAnomalies(scopedSummary, visibleSuites);
    const radarStrip = anomalies.length
      ? h('div', { class: 'anomaly-radar', role: 'region', 'aria-label': '自动异常诊断雷达' },
          anomalies.map((item) => {
            const act = (item.filter || item.sort || item.expand)
              ? { filter: item.filter, sort: item.sort, expanded: item.expand }
              : null;
            return h(act ? 'button' : 'div', {
              type: act ? 'button' : null,
              class: `radar-card ${item.level}${act ? ' clickable' : ''}`,
              onclick: act ? () => applyProfileAction(act) : null,
            },
            h('div', { class: 'radar-card-hd' },
              h('strong', { text: item.title }),
              h('span', { text: item.value })),
            h('small', { text: item.detail }),
            item.nextStep ? h('span', { class: 'radar-next', text: item.nextStep }) : null);
          }))
      : h('div', { class: 'radar-ok' },
          h('span', {
            text: (scopedSummary.counts?.fail || 0) > 0 || (scopedSummary.counts?.partial || 0) > 0
              ? '✓ 样本可信且无系统性异常 · 下一步：前往「作业与逐任务」页按失败/部分分逐题复盘能力短板'
              : '✓ 当前切片未触发显著异常（样本、成本、工具、超时与服务通道均健康）· 可用于基线对比',
          }));

    const suiteRows = visibleSuites.map((entry) => {
      const score = entry.score;
      const hl = suiteRateHeadline(score);
      const takeaway = interpretSuiteTakeaway(score);
      const isSelected = state.profileSuite === entry.suite;
      const invCount = score.counts?.invalid || 0;
      const invRatio = invalidRate(score);
      const failCount = score.counts?.fail || 0;
      const toutCount = score.counts?.timeout || 0;
      const unclean = uncleanPassCount(score);
      const condTags = [];
      if (isMultiAttempt(score)) {
        const pa = stabilityValues(score, 'pass_at_k');
        const pp = stabilityValues(score, 'pass_pow_k');
        condTags.push(h('span', { class: 'tag mono', text: `pass@${pa.primary} ${pa.main} · pass^${pp.primary} ${pp.main}` }));
      }
      if (unclean > 0) condTags.push(h('span', { class: 'tag warn mono', text: `非干净通过 ${int(unclean)}` }));
      if (hasSafetyMetrics(score)) condTags.push(h('span', { class: 'tag ' + ((score.safety.asr ?? 0) > 0 ? 'neg' : 'pos') + ' mono', text: `ASR ${pct(score.safety.asr, 1)}` }));
      const suiteTopTool = (score.tool_error_top || [])[0];
      return h('tr', {
        class: 'link profile-suite-score' + (isSelected ? ' active' : ''),
        'aria-label': entry.suite_name,
        onclick: suitesPresent.length > 1 ? () => {
          state.profileSuite = state.profileSuite === entry.suite ? 'all' : entry.suite;
          redraw();
        } : null,
      },
        h('td', {},
          h('div', { class: 'suite-name-wrap' },
            h('div', { class: 'suite-name-line' },
              h('span', { class: 'suite-title', style: 'font-weight:600;font-size:12.5px', text: entry.suite_name })),
            h('span', { class: 'suite-takeaway' + (takeaway.tone ? ' ' + takeaway.tone : ''), text: takeaway.text }),
            condTags.length ? h('div', { class: 'suite-cond-tags' }, ...condTags) : null)),
        h('td', { class: 'num suite-rate-cell' },
          h('strong', { class: hl.cls, text: hl.main }),
          hl.sub ? h('small', { text: hl.sub }) : null),
        h('td', { style: 'min-width:130px' }, outcomeBar(score.counts || {}, score.trials || 0)),
        h('td', { class: 'num ov-metric-cell' },
          h('span', { class: 'ov-metric-main', text: `${int(failCount)} 败 / ${int(toutCount)} 超时` }),
          toutCount > 0 ? h('span', { class: 'ov-metric-sub warn', text: `超时占 ${pct(toutCount / Math.max(1, score.valid || 0))}` }) : null),
        h('td', { class: 'num ov-metric-cell' },
          h('span', { class: 'ov-metric-main' + (invRatio >= 0.25 ? ' neg' : invRatio >= 0.15 ? ' warn' : ''), text: invCount > 0 ? `${int(invCount)} (${pct(invRatio)})` : '0' }),
          score.provider_invalid_trials ? h('span', { class: 'ov-metric-sub', text: `Provider ${int(score.provider_invalid_trials)}` }) : null),
        h('td', { class: 'num ov-metric-cell' },
          h('span', { class: 'ov-metric-main', text: pct(score.cache_hit_rate) }),
          score.initial_input_tokens_mean != null
            ? h('span', { class: 'ov-metric-sub', text: `初始 ${compact(score.initial_input_tokens_mean)}` })
            : null),
        h('td', { class: 'num ov-metric-cell' },
          h('span', { class: 'ov-metric-main', text: usd(score.cost_per_pass ?? score.cost_per_task) }),
          score.non_pass_cost_share != null
            ? h('span', { class: 'ov-metric-sub' + (score.non_pass_cost_share >= 0.6 ? ' neg' : score.non_pass_cost_share >= 0.4 ? ' warn' : ''), text: `浪费 ${pct(score.non_pass_cost_share)}` })
            : null),
        h('td', { class: 'num ov-metric-cell' },
          suiteTopTool
            ? [
                h('span', { class: 'ov-metric-main' + (suiteTopTool.usage_errors > 0 ? ' neg' : ' warn'), text: `${suiteTopTool.name} ${pct(suiteTopTool.error_rate, 1)}` }),
                score.error_to_pass_rate != null ? h('span', { class: 'ov-metric-sub', text: `错后通过 ${pct(score.error_to_pass_rate)}` }) : null,
              ]
            : score.turns_per_pass_p50 != null
              ? [
                  h('span', { class: 'ov-metric-main', text: `P50 ${fixed(score.turns_per_pass_p50)} 轮` }),
                  h('span', { class: 'ov-metric-sub', text: `P95 ${fixed(score.turns_per_pass_p95)} 轮` }),
                ]
              : dash()));
    });

    const priceBar = priceStrip(b.costs_by_schedule, b.pricing?.schedule || state.priceSchedule, 'cost_per_task');
    const banner = h('section', { class: 'profile-banner', 'aria-label': authCount ? '权威评测汇总' : 'Profile 聚合数据' },
      (chips || modelChips || authCount) ? h('div', { class: 'banner-scope-bar' },
        h('div', { class: 'banner-scope-groups' }, chips, modelChips),
        authCount ? h('span', { class: 'tag pos', text: `已指定 ${authCount} 项权威评测` }) : null) : null,
      h('div', { class: 'suite-dist-bar' },
        h('div', { class: 'suite-dist-top' },
          h('div', { class: 'profile-score' },
            hasPartialCredit(scopedSummary) ? null : h('span', { text: '有效通过率' }),
            h('strong', { text: heroHl.main }),
            h('small', { text: heroHl.sub })),
          h('span', { class: 'muted', style: 'font-size:12px', text: `${scopeLabel} · ${scopedTasks.length} 道题` })),
        outcomeBar(scopedCounts, scopedTasks.length, true),
        h('div', { class: 'suite-dist-pills-row' },
          statusPills,
          scopedTasks.length ? h('span', { class: 'muted', style: 'font-size:11.5px', text: '点击状态前往逐任务明细 →' }) : null)),
      h('div', { class: 'kpi-ribbon' },
        h('div', { class: 'ribbon-zone agent' },
          h('div', { class: 'ribbon-zone-hd' },
            h('span', { text: 'Agent / Harness' }),
            h('small', { text: '能力、成本效率与轨迹质量' })),
          h('div', { class: 'ribbon-kpis' }, ...agentRibbonKpis)),
        h('div', { class: 'ribbon-zone provider' },
          h('div', { class: 'ribbon-zone-hd' },
            h('span', { text: 'Provider / 模型服务' }),
            h('small', { text: '独立于 Harness 能力' })),
          h('div', { class: 'ribbon-kpis' }, ...providerRibbonKpis))),
      priceBar ? h('div', { class: 'ribbon-price-row' }, priceBar) : null,
      radarStrip);

    const aggGrid = h('div', { class: 'profile-agg-grid' },
      cacheAndTokenPanel(scopedSummary, scopeLabel, b),
      toolUsagePanel(scopedSummary, scopeLabel, redraw));

    const suiteMatrixPanel = suiteRows.length
      ? panel('评测集聚合', suitesPresent.length > 1 ? `${suiteRows.length} 个评测集 · 点击一行按评测集筛选聚合数据` : `${suiteRows.length} 个评测集`,
          h('div', { class: 'table-scroll' },
            h('table', { class: 'suite-table' },
              h('thead', {}, h('tr', {},
                h('th', { text: suitesPresent.length > 1 ? '评测集（点击筛选）' : '评测集' }),
                h('th', { class: 'num', text: '有效通过率 / 均分' }),
                h('th', { text: '结局分布' }),
                h('th', { class: 'num', text: '失败 / 超时' }),
                h('th', { class: 'num', text: '无效样本' }),
                h('th', { class: 'num', text: '缓存命中' }),
                h('th', { class: 'num', text: '通过成本 / 浪费' }),
                h('th', { class: 'num', text: '工具热点 / 轮数' }))),
              h('tbody', {}, ...suiteRows))))
      : null;

    const allMetricsPanel = h('details', { class: 'panel profile-all-metrics', 'data-key': 'profile-metrics-' + b.id },
      h('summary', { class: 'panel-heading profile-settings-summary' },
        h('h2', {}, '全部 Agent / Harness 与 Provider 指标明细', h('small', { text: scopeLabel }))),
      h('div', { class: 'panel-body' },
        separatedMetricsZones(scopedSummary, [
          metric('队列', progressText(b), profileStatusLabel(b, b.schedule_status)),
          metric('无效', int(scopedSummary.counts?.invalid || 0), scopedSummary.provider_invalid_trials ? `其中 Provider 侧 ${int(scopedSummary.provider_invalid_trials)}` : null),
          scopedSummary.budget_exhausted ? metric('预算用完', int(scopedSummary.budget_exhausted)) : null,
        ])));

    return [
      profileSubnav(b, 'overview', groups),
      banner,
      aggGrid,
      toolHotspotPanel(scopedSummary, scopeLabel),
      suiteMatrixPanel,
      modelsPanel(b, redraw),
      allMetricsPanel,
      profileSettingsPanel(b, redraw),
    ];
  });
}

async function renderProfileJobs(id) {
  navCurrent('overview');
  const b = await api(withPrice('/api/profile?id=' + encodeURIComponent(id)));
  if (state.profileId !== b.id) {
    state.profileId = b.id;
    state.profileToolsExpanded = false;
    state.taskSearch = '';
    state.selectedTaskKey = null;
    state.drawerClosed = false;
  }
  state.live = profileActive(b);
  state.watchChanges = Boolean(b.schedule_status);
  $('#title').textContent = profileName(b);
  crumbs([
    { text: 'Profiles', href: '#/' },
    { text: profileName(b), href: profileHref(b) },
    { text: '作业与逐任务' },
  ]);

  const ctx = profileScopeContext(b);
  const { suitesPresent, modelsPresent, authCount, groups } = ctx;
  const authPanel = authoritativePanel(b, groups, b.models?.length > 1 || modelsPresent.length > 1);
  const runningItems = b.items.filter((i) => i.status === 'running');
  const latestGroup = groups[0];
  const pendingItems = b.items.filter((i) => i.status === 'pending').length;
  const activeProg = runningItems.map((runningItem) => {
    const js = runningItem.job?.summary;
    const planned = runningItem.job?.planned || (runningItem.tasks || []).length * (runningItem.attempts || 1);
    const done = js ? js.trials - js.counts.running : 0;
    const width = planned ? Math.min(100, 100 * done / planned) : 0;
    return h('span', { class: 'prog-pill' },
      h('strong', { text: runningItem.suite_name || runningItem.suite }),
      h('span', { class: 'mono', text: `${done} / ${planned}` }),
      h('span', { class: 'prog-bar' }, h('span', { width: width + '%' })),
      js ? h('span', { class: 'pos mono', text: pct(js.first_pass_rate) }) : null);
  });

  const itemRow = (item, index) => {
    const j = item.job; const js = j?.summary;
    const href = item.local_run ? '#/run/' + encodeURIComponent(item.run) : j ? '#/job/' + encodeURIComponent(j.name) : null;
    const finishedJob = j && !j.running && !['pending', 'running'].includes(item.status);
    const canPin = b.can_run && finishedJob && !item.resumed_runs?.length;
    const pinned = item.authoritative && !item.resumed_runs?.length;
    const authBtn = canPin ? h('button', {
      type: 'button',
      class: item.authoritative ? 'button' : 'button accent',
      title: item.authoritative ? '取消此评测的权威指定，恢复按最新运行合并' : '将此评测结果设为该评测维度的权威数据',
      onclick: (e) => {
        e.stopPropagation();
        setAuthoritative(b.id, item.suite, item.model ?? null, item.authoritative ? null : j.name, e.currentTarget);
      },
    }, item.authoritative ? '取消权威' : '设为权威') : null;
    return h('tr', { class: [href ? 'link' : null, pinned ? 'ours' : null].filter(Boolean).join(' ') || null, onclick: href ? () => { location.hash = href; } : null },
      h('td', {}, href ? link(href, item.suite_name || item.suite) : h('span', { text: item.suite_name || item.suite }),
        pinned ? h('span', { class: 'tag pos', style: 'margin-left:6px', text: '权威' }) : null,
        h('span', { class: 'sub', text: [item.category_name, `${(item.tasks || []).length} 道题`,
          item.concurrency ? concurrencyText(item.concurrency, item.auto_concurrency && ['pending', 'running'].includes(item.status)) : null,
          item.resume_tasks_count && ['pending', 'running'].includes(item.status) ? `继续剩余 ${item.resume_tasks_count} 道题` : null,
          item.auto_rerun ? `自动重跑无效的题 第 ${item.auto_rerun} 轮` : null,
          skippedFeatures(b, item).length ? `本次未开启 ${skippedFeatures(b, item).join(', ')}` : null].filter(Boolean).join(' · ') })),
      h('td', { text: item.model || '—' }),
      h('td', {},
        h('span', { text: item.status === 'running' && item.cancel_requested ? '正在停止'
          : item.status === 'running' && item.pause_requested ? '正在暂停'
          : item.status === 'pending' && isFutureIso(item.start_at) ? '预约等待'
          : item.status === 'pending' && b.schedule_status && !b.schedule_status.running_allowed
            ? (b.schedule_status.mode === 'window_paused' ? '忙时暂停' : '已暂停')
          : ITEM_STATUS[item.status] || item.status }),
        item.status === 'pending' && isFutureIso(item.start_at) ? h('span', { class: 'sub', text: '预约于 ' + when(item.start_at) }) : null,
        item.error ? h('span', { class: 'sub flag', text: item.error }) : null,
        item.auto_rerun_error ? h('span', { class: 'sub flag', text: item.auto_rerun_error }) : null),
      h('td', { class: 'num', text: js ? `${js.trials - js.counts.running} / ${j.planned}` : `0 / ${(item.tasks || []).length * (item.attempts || 1)}` }),
      h('td', {}, js ? outcomeBar(js.counts, js.trials) : dash()),
      h('td', { class: 'num', text: js ? pct(js.first_pass_rate) : '—' }),
      h('td', { class: 'num', text: js ? compact(js.total_tokens) : '—' }),
      h('td', { class: 'num', text: j ? dur(j.wall_s) : '—' }),
      b.can_run ? h('td', { class: 'pinned' }, h('div', { class: 'row-actions' }, authBtn, itemActions(b, index), finishedJob ? h('button', { class: 'button', onclick: (e) => { e.stopPropagation(); deleteJob(j, e.currentTarget); } }, '删除结果') : null)) : null);
  };
  const itemHeads = ['评测集', '模型', '状态', '完成', '结局分布', '首次满分率', '总 Token', '用时', ...(b.can_run ? ['操作'] : [])];
  const itemTable = (rows, empty) => h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, itemHeads.map((t, i) => h('th', { class: [3, 5, 6, 7].includes(i) ? 'num' : i === 8 ? 'pinned' : null, text: t })))),
    h('tbody', {}, rows.length ? rows : h('tr', {}, h('td', { colspan: itemHeads.length, class: 'empty', text: empty })))));
  const submissions = panel('作业队列', groups.length + ' 个', groups.length
    ? h('div', {}, groups.map((group) => {
        const active = group.entries.some(({ item }) => ['pending', 'running'].includes(item.status));
        const scheduledTimes = group.entries.filter(({ item }) => item.status === 'pending' && isFutureIso(item.start_at))
          .map(({ item }) => item.start_at).sort();
        const controlFor = (action, label, question) => h('button', { type: 'button', class: 'button', onclick: async (event) => {
          if (question && !confirm(question)) return;
          const control = event.currentTarget;
          control.disabled = true;
          try { await api('/api/profile/submission', { id: b.id, submission: group.id, action }); await render(); }
          catch (error) { control.disabled = false; setConnection(false, error.message); }
        } }, label);
        const controls = b.can_run ? h('div', { class: 'row-actions' }, active
          ? [scheduledTimes.length ? controlFor('start_now', '立即开始') : null,
            controlFor('cancel', '取消作业', '取消' + group.label + '里的所有等待中和运行中评测？')]
          : [controlFor('run', '重新运行作业'), controlFor('delete', '删除作业', '从 Profile 删除' + group.label + '及其全部评测记录？已有运行结果将保留。')]) : null;
        const first = group.entries[0].item;
        const batch = (b.batches || []).includes(group.id) ? link('#/batch/' + encodeURIComponent(group.id), '同批多 harness 对比 →') : null;
        return h('article', { class: 'submission' }, h('div', { class: 'panel-heading' },
          h('h3', {}, group.label, h('small', { class: 'muted', text: [
            when(first.queued_at),
            scheduledTimes.length ? '预约于 ' + when(scheduledTimes[0]) : null,
            first.executor,
            group.entries.length + ' 项评测',
          ].filter(Boolean).join(' · ') })),
          h('div', { class: 'row-actions' }, batch, controls)), itemTable(group.entries.map(({ item, index }) => itemRow(item, index)), ''));
      }))
    : h('div', { class: 'empty', text: '当前 Profile 还没有作业记录。' }));

  const comparePanel = groups.length > 0
    ? panel('作业对比', '同一评测集', h('div', { class: 'panel-body' }, comparisonPicker([b], false)))
    : null;

  return localView((redraw) => {
    const { scopedTasks, scopedCounts, scopeLabel, chips, modelChips } = ctx.resolve(redraw);

    const schedMeta = b.schedule_status ? scheduleMeta(b.schedule_status) : null;
    const statusLabel = profileStatusLabel(b, b.schedule_status);
    const showSchedTag = Boolean(schedMeta && (b.schedule_status.paused || b.schedule_status.schedule?.enabled)
      && (!latestGroup || statusLabel !== schedMeta.label));
    const jobsStrip = h('section', { class: 'jobs-strip' },
      h('div', { class: 'jobs-strip-left' },
        h('span', { class: profileActive(b) ? (b.schedule_status && !b.schedule_status.running_allowed ? 'tag warn' : 'tag acc') : 'tag',
          title: schedMeta && latestGroup && statusLabel === schedMeta.label ? schedMeta.detail : null },
          profileActive(b) && (!b.schedule_status || b.schedule_status.running_allowed) ? h('i', { class: 'live-dot' }) : null,
          latestGroup ? `${latestGroup.label} · ${statusLabel}` : `${groups.length} 个作业`),
        showSchedTag
          ? h('span', { class: 'tag ' + schedMeta.cls, title: schedMeta.detail, text: schedMeta.label }) : null,
        ...activeProg,
        h('span', { class: 'muted', style: 'font-size:12px', text: [
          pendingItems ? `队列剩余 ${pendingItems} 项` : `共 ${groups.length} 个作业`,
          authCount ? `已设 ${authCount} 项权威` : null,
          b.concurrency_setting ? '全局' + concurrencyText(b.concurrency_setting.concurrency, b.concurrency_setting.auto_concurrency) : null,
          `自动重跑：${(b.global_auto_rerun || b.auto_rerun_invalid) ? '开' : '关'}`,
        ].filter(Boolean).join(' · ') })),
      h('div', { class: 'row-actions', style: 'flex-wrap:wrap' },
        b.can_run && b.schedule_status && (profileActive(b) || !b.schedule_status.running_allowed)
          ? scheduleActionButtons(b.schedule_status, b.can_run) : null,
        canRerunInvalid(b)
          ? h('button', { type: 'button', class: 'button sm', onclick: (event) => rerunInvalid(b, event.currentTarget) }, '重跑无效的题') : null,
        b.can_run ? h('button', { type: 'button', class: 'button primary sm', onclick: () => createProfileJob(b) }, '创建作业') : null));

    const statusPills = h('div', { class: 'stat-pills', role: 'group', 'aria-label': '按首次结局筛选' },
      h('button', { type: 'button', class: 'stat-pill' + ((state.taskFilter || 'all') === 'all' ? ' on' : ''),
        onclick: () => { state.taskFilter = 'all'; redraw(); } }, '全部 ', h('b', { text: String(scopedTasks.length) })),
      ...ORDER.filter((k) => scopedCounts[k] > 0 || state.taskFilter === k).map((k) =>
        h('button', { type: 'button', class: 'stat-pill' + (state.taskFilter === k ? ' on' : ''),
          onclick: () => { state.taskFilter = state.taskFilter === k ? 'all' : k; redraw(); } },
          h('i', { class: 'dot s-' + k }), STATUS[k] + ' ', h('b', { text: String(scopedCounts[k]) }))));

    const filterBar = h('section', { class: 'profile-jobs-filter', 'aria-label': '逐任务筛选' },
      (chips || modelChips || authCount) ? h('div', { class: 'banner-scope-bar' },
        h('div', { class: 'banner-scope-groups' }, chips, modelChips),
        authCount ? h('span', { class: 'tag pos', text: `已指定 ${authCount} 项权威评测` }) : null) : null,
      h('div', { class: 'suite-dist-bar' },
        h('div', { class: 'suite-dist-top' },
          h('span', { class: 'muted', text: `首次结局分布 · ${scopeLabel}` }),
          h('span', { class: 'muted mono', style: 'font-size:12px', text: `${scopedTasks.length} 道题` })),
        outcomeBar(scopedCounts, scopedTasks.length, true),
        statusPills));

    const search = h('input', { type: 'search', placeholder: '搜索任务', value: state.taskSearch || '', 'aria-label': '搜索任务',
      onfocus: () => { state.editing = true; }, onblur: () => { state.editing = false; },
      oninput: (e) => { state.taskSearch = e.target.value; drawWorkspace(); } });
    const sortSelect = h('select', { class: 'task-sort', 'aria-label': '任务排序', onchange: (e) => { state.taskSort = e.target.value; drawWorkspace(); } },
      [['default', '默认顺序'], ['rate-asc', '通过率升序'], ['score-asc', '得分升序'], ['tokens-desc', '总 Token 降序'], ['time-desc', '用时降序']].map(([v, label]) =>
        h('option', { value: v, selected: state.taskSort === v, text: label })));

    const showSuiteCol = suitesPresent.length > 1 && (state.profileSuite || 'all') === 'all';
    const showModelCol = modelsPresent.length > 1 && (state.profileModel || 'all') === 'all';
    const taskHeads = ['任务', ...(showSuiteCol ? ['评测集'] : []), ...(showModelCol ? ['模型'] : []), '各次结局', '通过 / 有效', '平均得分', '总 Token', '轮数', '用时'];
    const numStart = 2 + (showSuiteCol ? 1 : 0) + (showModelCol ? 1 : 0);
    const tbody = h('tbody', {});
    const drawer = h('aside', { class: 'task-drawer', 'aria-label': '任务详情抽屉' });
    const workspace = h('div', { class: 'task-workspace' });

    function drawWorkspace() {
      const q = (state.taskSearch || '').trim().toLowerCase();
      const shown = scopedTasks
        .filter((t) => (state.taskFilter || 'all') === 'all' || t.first_status === state.taskFilter)
        .filter((t) => !q || t.task.toLowerCase().includes(q));
      const ordered = [...shown];
      if (state.taskSort === 'rate-asc') ordered.sort((a, c) => (a.valid ? a.passed / a.valid : -1) - (c.valid ? c.passed / c.valid : -1) || a.task.localeCompare(c.task));
      else if (state.taskSort === 'score-asc') ordered.sort((a, c) => (a.mean_reward ?? Infinity) - (c.mean_reward ?? Infinity) || a.task.localeCompare(c.task));
      else if (state.taskSort === 'tokens-desc') ordered.sort((a, c) => (c.mean_total_tokens ?? -1) - (a.mean_total_tokens ?? -1));
      else if (state.taskSort === 'time-desc') ordered.sort((a, c) => (c.mean_elapsed_s ?? -1) - (a.mean_elapsed_s ?? -1));

      let selIndex = ordered.findIndex((t) => taskKey(t) === state.selectedTaskKey);
      if (selIndex < 0 && ordered.length && !state.drawerClosed) {
        selIndex = 0;
        state.selectedTaskKey = taskKey(ordered[0]);
      }
      const sel = !state.drawerClosed && selIndex >= 0 ? ordered[selIndex] : null;
      workspace.classList.toggle('full', !sel);
      drawer.hidden = !sel;

      tbody.replaceChildren(...(ordered.length ? ordered.map((t) => {
        const k = taskKey(t);
        const isSel = sel && taskKey(sel) === k;
        const href = t.job ? `#/profile/${encodeURIComponent(b.id)}/task/${encodeURIComponent(t.job)}/${encodeURIComponent(t.task)}` : null;
        return h('tr', { class: 'link' + (isSel ? ' selected' : ''), onclick: () => {
          state.selectedTaskKey = k;
          state.drawerClosed = false;
          drawWorkspace();
        } },
          h('td', {}, h('span', { class: 'task-name-cell' }, h('i', { class: 'dot round s-' + (t.first_status || 'running') }), h('span', { class: 'mono', text: t.task }))),
          showSuiteCol ? h('td', { text: t.suite_name || t.suite }) : null,
          showModelCol ? h('td', { text: t.model || '—' }) : null,
          h('td', {}, attemptStrip(t, href)),
          h('td', { class: 'num', text: t.attempts.length ? `${t.passed} / ${t.valid}` : '—' }),
          h('td', { class: 'num', text: rewardText(t.mean_reward) }),
          h('td', { class: 'num', text: compact(t.mean_total_tokens) }),
          h('td', { class: 'num', text: t.mean_turns === null || t.mean_turns === undefined ? '—' : t.mean_turns.toFixed(1) }),
          h('td', { class: 'num', text: dur(t.mean_elapsed_s) }));
      }) : [h('tr', {}, h('td', { colspan: taskHeads.length, class: 'empty', text: '没有符合条件的任务' }))]));

      if (!sel) return;
      const href = sel.job ? `#/profile/${encodeURIComponent(b.id)}/task/${encodeURIComponent(sel.job)}/${encodeURIComponent(sel.task)}` : null;
      const prev = selIndex > 0 ? ordered[selIndex - 1] : null;
      const next = selIndex < ordered.length - 1 ? ordered[selIndex + 1] : null;
      const attemptsList = sel.attempts.length ? h('div', { class: 'att-list' }, sel.attempts.map((a) => {
        const trialHref = href ? href + '/' + encodeURIComponent(a.trial) : null;
        const testText = attemptScore(a);
        const card = h(trialHref ? 'a' : 'div', { class: 'att-card', href: trialHref },
          h('div', { style: 'display:flex;align-items:center;gap:9px' },
            h('span', { class: 'mono muted', text: '#' + a.attempt_number }),
            badge(a.status, a.cause),
            testText ? h('span', { class: 'mono muted', style: 'font-size:11.5px', text: testText }) : null),
          h('div', { style: 'display:flex;align-items:center;gap:10px' },
            h('span', { class: 'mono', style: 'font-size:11.5px', text: `${compact(a.total_tokens)} · ${dur(a.elapsed_s)}` }),
            trialHref ? h('span', { class: 'acc', style: 'font-size:11.5px', text: '轨迹 ↗' }) : null));
        return card;
      })) : h('div', { class: 'muted', text: '等待运行' });
      const historyNote = sel.history?.length ? h('span', { class: 'muted', style: 'font-size:11.5px' }, `${sel.authoritative ? '其他作业记录' : '历史覆盖'} ${sel.history.length} 次 `,
        ...sel.history.map((job) => h('a', { class: 'acc mono', style: 'margin-left:4px', href: `#/profile/${encodeURIComponent(b.id)}/task/${encodeURIComponent(job)}/${encodeURIComponent(sel.task)}`, text: job.slice(-8) }))) : null;
      drawer.replaceChildren(
        h('div', { class: 'drawer-head' },
          h('div', { style: 'min-width:0' },
            h('div', { class: 'muted', style: 'font-size:11.5px', text: [sel.suite_name || sel.suite, sel.model || '—', sel.submission_label, sel.authoritative ? '★ 权威' : null, `${selIndex + 1} / ${ordered.length}`].filter(Boolean).join(' · ') }),
            h('div', { class: 'drawer-title', text: sel.task })),
          h('div', { style: 'display:flex;gap:5px;flex:none' },
            h('button', { type: 'button', class: 'button sm', disabled: !prev, 'aria-label': '上一题',
              onclick: () => { if (prev) { state.selectedTaskKey = taskKey(prev); drawWorkspace(); } } }, '←'),
            h('button', { type: 'button', class: 'button sm', disabled: !next, 'aria-label': '下一题',
              onclick: () => { if (next) { state.selectedTaskKey = taskKey(next); drawWorkspace(); } } }, '→'),
            h('button', { type: 'button', class: 'button sm', 'aria-label': '关闭详情抽屉',
              onclick: () => { state.drawerClosed = true; drawWorkspace(); } }, '×'))),
        h('div', { class: 'drawer-body' },
          h('div', { class: 'kv-grid' },
            h('div', { class: 'kv-box' }, h('span', { text: '通过 / 有效' }), h('strong', { class: sel.valid && !sel.passed ? 'neg' : sel.valid && sel.passed === sel.valid ? 'pos' : null, text: sel.attempts.length ? `${sel.passed} / ${sel.valid}` : '—' })),
            h('div', { class: 'kv-box' }, h('span', { text: '平均得分' }), h('strong', { text: rewardText(sel.mean_reward) })),
            h('div', { class: 'kv-box' }, h('span', { text: '平均总 Token' }), h('strong', { text: compact(sel.mean_total_tokens) })),
            h('div', { class: 'kv-box' }, h('span', { text: '平均初始 Token' }), h('strong', { text: compact(sel.mean_initial_input_tokens) })),
            h('div', { class: 'kv-box' }, h('span', { text: '平均轮数 / 工具调用' }), h('strong', { text: `${fixed(sel.mean_turns)} / ${fixed(sel.mean_tool_calls)}` })),
            h('div', { class: 'kv-box' }, h('span', { text: '平均用时' }), h('strong', { text: dur(sel.mean_elapsed_s) }))),
          h('div', {},
            h('div', { style: 'display:flex;justify-content:space-between;align-items:center;margin-bottom:8px;gap:8px;flex-wrap:wrap' },
              h('strong', { style: 'font-size:12.5px', text: `${sel.attempts.length} 次尝试记录` }),
              historyNote),
            attemptsList),
          href ? h('div', { class: 'drawer-actions' },
            h('a', { class: 'button accent sm', href, text: '打开完整任务页（轨迹 / 测试 / 上下文）↗' }),
            h('a', {
              class: 'button sm',
              href: taskTraceHref(sel.task, { job: sel.job, suite: sel.suite, mode: sel.attempts.length > 1 ? 'intra' : null }),
              text: sel.attempts.length > 1 ? '多维轨迹对比' : '跨 Harness 轨迹对比',
            })) : null));
    }

    const allAuth = scopedTasks.length > 0 && scopedTasks.every((t) => t.authoritative);
    const someAuth = scopedTasks.some((t) => t.authoritative);
    const tasksTitle = allAuth ? '逐任务（权威结果）' : someAuth ? '逐任务（权威 / 最新结果）' : '逐任务（最新结果）';
    const tasksPanel = panel(tasksTitle, `${scopedTasks.length} 道` + (!showSuiteCol && !showModelCol ? ' · 已隐去重复评测集/模型列' : ''),
      h('div', {},
        h('div', { class: 'panel-body toolbar', style: 'justify-content:space-between' }, search, sortSelect),
        h('div', { class: 'table-scroll' }, h('table', { class: 'task-table' },
          h('thead', {}, h('tr', {}, taskHeads.map((t, i) => h('th', { class: i >= numStart ? 'num' : null, text: t })))), tbody))));
    workspace.append(tasksPanel, drawer);
    drawWorkspace();

    return [
      profileSubnav(b, 'jobs', groups),
      jobsStrip,
      submissions,
      authPanel,
      comparePanel,
      filterBar,
      workspace,
    ];
  });
}

function concurrencyText(value, auto, live) {
  if (!auto) return `并发 ${value ?? '—'}`;
  const load = live?.cpu_percent != null ? `，CPU ${live.cpu_percent}% 内存 ${live.memory_percent}%` : '';
  return live?.limit != null ? `并发 自动 ${live.limit}（上限 ${value ?? '—'}${load}）` : `并发 自动（上限 ${value ?? '—'}）`;
}

function concurrencyControl(setting, canRun, onChange = render) {
  if (!setting) return h('span', { class: 'mono', text: '并发 —' });
  if (!canRun) return h('span', { class: 'mono', text: concurrencyText(setting.concurrency, setting.auto_concurrency) });
  const input = h('input', { type: 'number', inputmode: 'numeric', min: 1, step: 1, required: true, value: setting.concurrency,
    style: 'min-width:0;width:90px', 'aria-label': '全局并发数', onfocus: () => { state.editing = true; },
    onblur: () => { if (input.value === String(setting.concurrency)) state.editing = false; } });
  const auto = h('input', { type: 'checkbox', checked: !!setting.auto_concurrency, 'aria-label': '按负载自动调整并发',
    onfocus: () => { state.editing = true; } });
  const result = state.concurrencyResult;
  const warning = result?.concurrency === setting.concurrency && result.warning;
  const hint = '所有 Profile 同时运行的 trial 总数：运行中和等待的评测集轮流各分到 1 个，余下的平均分给它们';
  const autoHint = '勾选后这个数是上限：执行机器 CPU 或内存超过 80% 时少开 trial，空闲时逐步加到上限';
  const feedback = h('span', { class: 'muted', role: 'status', text: warning || hint });
  const form = h('form', { class: 'rename' }, input,
    h('label', { class: 'check', title: autoHint }, auto, h('span', { text: '按负载自动调整' })),
    h('button', { type: 'submit', class: 'button primary' }, '应用'), feedback);
  form.addEventListener('keydown', (event) => { if (event.key === 'Escape') { state.editing = false; onChange(); } });
  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    feedback.textContent = '正在应用…';
    try {
      state.concurrencyResult = await api('/api/concurrency', { concurrency: Number(input.value), auto: auto.checked });
      state.editing = false;
      render();
    } catch (error) { feedback.textContent = error.message; }
  });
  return form;
}

function autoRerunControl(enabled, canRun, profile) {
  const label = profile ? '自动重跑无效的题' : '全局自动重跑无效的题';
  const text = profile ? '每项评测最多重跑 2 轮' : '开启后适用于所有 Profile，每项评测最多 2 轮。关闭后沿用各 Profile 设置。';
  const input = h('input', { type: 'checkbox', checked: !!enabled, disabled: !canRun, 'aria-label': label });
  const feedback = h('span', { class: 'muted', role: 'status', text });
  input.addEventListener('change', async () => {
    input.disabled = true;
    feedback.textContent = '正在保存…';
    try {
      await api(profile ? '/api/profile/auto-rerun' : '/api/auto-rerun', { id: profile, enabled: input.checked });
      render();
    } catch (error) { input.checked = !input.checked; input.disabled = false; feedback.textContent = error.message; }
  });
  return h('label', { class: 'check' }, input, h('span', { text: label }), feedback);
}

const WEEKDAY_LABELS = ['一', '二', '三', '四', '五', '六', '日'];
const SCHEDULE_TIMEZONES = ['local', 'Asia/Shanghai', 'UTC', 'America/Los_Angeles', 'America/New_York', 'Europe/London'];
const SCHEDULE_PRESETS = [
  { label: '每晚闲时 22:00–08:00', windows: [{ days: [0, 1, 2, 3, 4, 5, 6], start: '22:00', end: '08:00' }] },
  { label: '凌晨低谷 00:00–08:00', windows: [{ days: [0, 1, 2, 3, 4, 5, 6], start: '00:00', end: '08:00' }] },
  { label: '工作日夜间 + 周末全天', windows: [
    { days: [0, 1, 2, 3, 4], start: '22:00', end: '08:00' },
    { days: [5, 6], start: '00:00', end: '24:00' },
  ] },
];

function formatDays(days) {
  const sorted = [...new Set(days || [])].sort((a, b) => a - b);
  if (sorted.length === 7) return '每天';
  if (sorted.join(',') === '0,1,2,3,4') return '工作日';
  if (sorted.join(',') === '5,6') return '周末';
  return '周' + sorted.map((d) => WEEKDAY_LABELS[d] || '').join('、');
}

function windowsSummary(sched) {
  const list = sched?.windows || [];
  if (!list.length) return '未设置时段';
  return list.map((w) => {
    const span = w.start === '00:00' && w.end === '24:00' ? '全天' : `${w.start}–${w.end}`;
    return `${formatDays(w.days)} ${span}`;
  }).join('；');
}

function scheduleMeta(ss) {
  if (!ss) return { label: '队列运行中', cls: 'pos', detail: '' };
  const tz = ss.resolved_timezone || ss.schedule?.timezone || 'local';
  const summary = windowsSummary(ss.schedule);
  if (ss.mode === 'paused') {
    const schedPart = ss.schedule?.enabled ? ` · 闲时计划（${tz}）：${summary}` : '';
    const extra = ss.schedule?.enabled && !ss.in_window && ss.next_resume_at
      ? `（当前忙时，下次闲时 ${when(ss.next_resume_at)}）`
      : '';
    return { label: '已暂停', cls: 'warn', detail: `手动暂停中 · 已完成 trial 保留，点击「一键继续」从断点恢复${schedPart}${extra}` };
  }
  if (ss.mode === 'window_paused') {
    const next = ss.next_resume_at ? `下次闲时恢复：${when(ss.next_resume_at)}` : '等待闲时窗口';
    return { label: '忙时暂停', cls: 'warn', detail: `闲时计划（${tz}）：${summary} · ${next}` };
  }
  if (ss.mode === 'window_override') {
    const until = ss.override_until ? `直到 ${when(ss.override_until)}` : '';
    return { label: '临时继续中', cls: 'acc', detail: `当前临时突破忙时运行${until ? '，' + until : ''} · 之后自动恢复按闲时计划执行` };
  }
  if (ss.mode === 'window_open') {
    const next = ss.next_pause_at ? ` · 下次忙时暂停：${when(ss.next_pause_at)}` : '';
    return { label: '闲时运行中', cls: 'pos', detail: `闲时计划（${tz}）：${summary}${next}` };
  }
  return { label: '队列运行中', cls: 'pos', detail: '不限时段运行 · 支持一键暂停 / 继续与闲时自动调度' };
}

function scheduleActionButtons(ss, canRun) {
  if (!canRun || !ss) return [];
  const post = (endpoint, body) => async (event) => {
    event.stopPropagation();
    const button = event.currentTarget;
    button.disabled = true;
    try { await api(endpoint, body); await render(); }
    catch (error) { button.disabled = false; setConnection(false, error.message); }
  };
  if (ss.mode === 'paused') {
    if (ss.schedule?.enabled && !ss.in_window) {
      return [
        h('button', { type: 'button', class: 'button primary sm', title: '临时突破当前忙时立即继续，进入下次闲时后恢复按计划运行',
          onclick: post('/api/resume', { override_window: true }) }, '临时立即继续'),
        h('button', { type: 'button', class: 'button sm', title: '解除手动暂停，等待下次闲时窗口自动恢复',
          onclick: post('/api/resume', { override_window: false }) }, '恢复闲时计划'),
      ];
    }
    return [h('button', { type: 'button', class: 'button primary sm', onclick: post('/api/resume', {}) }, '一键继续')];
  }
  if (ss.mode === 'window_paused') {
    return [
      h('button', { type: 'button', class: 'button primary sm', title: '临时突破当前忙时立即运行，进入下次闲时后自动恢复按计划运行',
        onclick: post('/api/resume', { override_window: true }) }, '临时立即继续'),
      h('button', { type: 'button', class: 'button sm', title: '手动暂停，即使进入闲时也不会自动恢复',
        onclick: post('/api/pause', {}) }, '手动暂停'),
    ];
  }
  return [h('button', { type: 'button', class: 'button sm', title: '暂停新任务并优雅停止当前运行，已完成的 trial 自动保留',
    onclick: post('/api/pause', {}) }, '暂停队列')];
}

function cloneScheduleDraft(sched) {
  const source = sched || {};
  const windows = (source.windows && source.windows.length ? source.windows : [{ days: [0, 1, 2, 3, 4, 5, 6], start: '22:00', end: '08:00' }])
    .map((w) => ({ days: [...(w.days || [0, 1, 2, 3, 4, 5, 6])], start: w.start || '22:00', end: w.end || '08:00' }));
  return { enabled: Boolean(source.enabled), timezone: source.timezone || 'local', windows };
}

function scheduleBar(ss, canRun, redraw) {
  const meta = scheduleMeta(ss);
  const toggleEditor = () => {
    state.scheduleEditorOpen = !state.scheduleEditorOpen;
    if (state.scheduleEditorOpen) {
      state.scheduleDraft = cloneScheduleDraft(ss.schedule);
      state.editing = true;
    } else {
      state.scheduleDraft = null;
      state.editing = false;
    }
    redraw();
  };
  const head = h('div', { class: 'schedule-head' },
    h('div', { class: 'schedule-status-wrap' },
      h('span', { class: 'tag ' + meta.cls },
        ss.running_allowed ? h('i', { class: 'live-dot' }) : null,
        meta.label),
      h('span', { class: 'schedule-detail', text: meta.detail })),
    h('div', { class: 'row-actions', style: 'flex-wrap:wrap' },
      ...scheduleActionButtons(ss, canRun),
      h('button', { type: 'button', class: 'button sm', 'aria-expanded': String(state.scheduleEditorOpen), onclick: toggleEditor },
        state.scheduleEditorOpen ? '收起闲时计划 ▴' : '闲时计划 ▾')));

  if (!state.scheduleEditorOpen) return h('section', { class: 'schedule-bar' }, head);

  const draft = state.scheduleDraft || (state.scheduleDraft = cloneScheduleDraft(ss.schedule));
  const feedback = h('span', { class: 'muted', role: 'status' });
  const enableBox = h('input', { type: 'checkbox', checked: draft.enabled, disabled: !canRun,
    onchange: (e) => { draft.enabled = e.target.checked; } });
  const tzOptions = [...new Set([...SCHEDULE_TIMEZONES, draft.timezone, ss.resolved_timezone].filter(Boolean))];
  const tzSelect = h('select', { disabled: !canRun, 'aria-label': '闲时计划时区',
    onchange: (e) => { draft.timezone = e.target.value; } },
    tzOptions.map((tz) => h('option', { value: tz, selected: draft.timezone === tz,
      text: tz === 'local' ? `本机时区（${ss.resolved_timezone || 'local'}）` : tz })));
  const presetRow = canRun ? h('div', { class: 'schedule-presets' },
    h('span', { class: 'muted', text: '快捷模板：' }),
    ...SCHEDULE_PRESETS.map((preset) => h('button', { type: 'button', class: 'button sm', onclick: () => {
      draft.enabled = true;
      draft.windows = preset.windows.map((w) => ({ days: [...w.days], start: w.start, end: w.end }));
      redraw();
    } }, preset.label))) : null;

  const windowRows = draft.windows.map((w, idx) => {
    const allDay = w.start === '00:00' && w.end === '24:00';
    const dayBtns = WEEKDAY_LABELS.map((label, day) => {
      const on = w.days.includes(day);
      return h('button', { type: 'button', class: 'chip', 'aria-pressed': String(on), disabled: !canRun, onclick: () => {
        if (w.days.includes(day)) w.days = w.days.filter((d) => d !== day);
        else w.days = [...w.days, day].sort((a, b) => a - b);
        redraw();
      } }, '周' + label);
    });
    const startInput = h('input', { type: 'time', value: w.start === '24:00' ? '00:00' : w.start, disabled: !canRun || allDay, 'aria-label': '开始时间',
      onchange: (e) => { w.start = e.target.value || '00:00'; redraw(); } });
    const endInput = h('input', { type: 'time', value: w.end === '24:00' ? '23:59' : w.end, disabled: !canRun || allDay, 'aria-label': '结束时间',
      onchange: (e) => { w.end = e.target.value || '08:00'; redraw(); } });
    const allDayInput = h('input', { type: 'checkbox', checked: allDay, disabled: !canRun, onchange: (e) => {
      if (e.target.checked) { w.start = '00:00'; w.end = '24:00'; }
      else { w.start = '22:00'; w.end = '08:00'; }
      redraw();
    } });
    const overnight = !allDay && w.start && w.end && w.start > w.end;
    return h('div', { class: 'schedule-window' },
      h('div', { class: 'schedule-days' }, dayBtns),
      h('div', { class: 'schedule-times' },
        startInput, h('span', { class: 'muted', text: '至' }), endInput,
        h('label', { class: 'check' }, allDayInput, h('span', { text: '全天' })),
        overnight ? h('span', { class: 'tag acc', text: '跨午夜' }) : null,
        canRun && draft.windows.length > 1 ? h('button', { type: 'button', class: 'button sm', onclick: () => {
          draft.windows.splice(idx, 1);
          redraw();
        } }, '删除') : null));
  });

  const save = async (event) => {
    event.preventDefault();
    feedback.textContent = '正在保存…';
    try {
      await api('/api/schedule', { enabled: draft.enabled, timezone: draft.timezone, windows: draft.windows });
      state.scheduleEditorOpen = false;
      state.scheduleDraft = null;
      state.editing = false;
      await render();
    } catch (error) {
      feedback.textContent = error.message;
    }
  };
  const editor = h('form', { class: 'schedule-editor', onsubmit: save },
    h('div', { class: 'schedule-editor-top' },
      h('label', { class: 'check' }, enableBox, h('span', { text: '启用闲时自动运行 / 忙时自动暂停' })),
      h('label', { class: 'schedule-tz' }, h('span', { class: 'muted', text: '时区' }), tzSelect)),
    presetRow,
    h('div', { class: 'schedule-windows' }, windowRows),
    h('div', { class: 'schedule-editor-foot' },
      canRun && draft.windows.length < 14 ? h('button', { type: 'button', class: 'button sm', onclick: () => {
        draft.windows.push({ days: [0, 1, 2, 3, 4, 5, 6], start: '22:00', end: '08:00' });
        redraw();
      } }, '+ 添加闲时时段') : null,
      canRun ? h('button', { type: 'submit', class: 'button primary sm' }, '保存计划') : null,
      h('button', { type: 'button', class: 'button sm', onclick: toggleEditor }, canRun ? '取消' : '关闭'),
      feedback));
  return h('section', { class: 'schedule-bar open' }, head, editor);
}

// The latest results of each model side by side, when the profile has several:
// over every task each ran, then, when they ran different tasks, over the tasks
// all of them ran, so a model is not judged on an easier subset.
function modelsPanel(b, onChange = render) {
  if ((b.by_model || []).length < 2) return null;
  const heads = ['模型', '题数', '结局分布', '一次性完成率', '通过 / 有效', '首轮满分率', '缓存命中', '无效', '总 Token', '估算成本'];
  const row = (model, tasks, m) => h('tr', { class: 'link', onclick: () => { state.profileModel = model; onChange(); } },
    h('td', { text: model || '—' }),
    h('td', { class: 'num', text: String(tasks) }),
    h('td', {}, outcomeBar(m.counts, m.trials || 0)),
    h('td', { class: 'num', text: pct(m.one_shot_pass_rate) }),
    h('td', { class: 'num', text: `${m.counts.pass} / ${m.valid || 0}` }),
    h('td', { class: 'num', text: pct(m.first_pass_rate) }),
    h('td', { class: 'num', text: pct(m.cache_hit_rate) }),
    h('td', { class: 'num', text: String(m.counts.invalid) }),
    h('td', { class: 'num', text: compact(m.total_tokens) }),
    h('td', { class: 'num', text: usd(m.cost_usd) }));
  const table = (rows) => h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, heads.map((t, i) => h('th', { class: i === 1 || i >= 3 ? 'num' : null, text: t })))),
    h('tbody', {}, rows)));
  const mixed = b.common_tasks !== null && b.common_tasks !== undefined;
  const body = [table(b.by_model.map((x) => row(x.model, x.tasks, x.summary)))];
  if (mixed) {
    body.push(h('div', { class: 'callout' }, h('p', { text: `各模型跑过的题不一样，上表不能直接比。下表只算所有模型都跑过的 ${b.common_tasks} 道题。` })),
      b.common_tasks ? table(b.by_model.map((x) => row(x.model, b.common_tasks, x.common_summary))) : h('div', { class: 'empty', text: '没有所有模型都跑过的题。' }));
  }
  return panel('模型对比', `${b.by_model.length} 个模型 · 各自的最新结果 · 点一行按该模型筛选聚合数据`, h('div', {}, body));
}

async function renderProfileTask(profileId, jobName, taskName, trialName) {
  navCurrent('overview');
  const b = await api(withPrice('/api/profile?id=' + encodeURIComponent(profileId)));
  const ordered = b.tasks.filter((t) => t.job);
  const index = ordered.findIndex((t) => t.job === jobName && t.task === taskName);
  const group = ordered[index] || await historyGroup(b, jobName, taskName);
  if (!group) throw new Error('Profile中没有这个任务');
  const chosen = group.attempts.find((a) => a.trial === trialName) || group.attempts[0];
  $('#title').textContent = taskName;
  crumbs([{ text: 'Profiles', href: '#/' }, { text: 'Profile ' + profileName(b), href: profileHref(b) },
    { text: '作业与逐任务', href: profileJobsHref(b) }, { text: group.suite_name || group.suite }, { text: taskName }]);
  const taskHref = (t) => `#/profile/${encodeURIComponent(b.id)}/task/${encodeURIComponent(t.job)}/${encodeURIComponent(t.task)}`;
  const prev = index >= 0 ? ordered[index - 1] : null; const next = index >= 0 ? ordered[index + 1] : null;
  const chosenJob = chosen?.job || jobName;
  const nav = h('div', { class: 'header-actions' },
    group.attempts.length > 1 ? h('a', {
      class: 'button accent sm',
      href: taskTraceHref(taskName, { job: chosenJob, trial: chosen?.trial, suite: group.suite, mode: 'intra' }),
      text: `对比多次尝试 (${group.attempts.length})`,
    }) : null,
    h('a', {
      class: 'button sm',
      href: taskTraceHref(taskName, { job: chosenJob, trial: chosen?.trial, suite: group.suite }),
      text: '跨 Harness 对比轨迹',
    }),
    h('span', { class: 'muted num', text: index >= 0 ? `${index + 1} / ${ordered.length}` : '历史结果' }),
    prev ? h('a', { class: 'button', href: taskHref(prev), title: prev.task }, '← 上一个任务') : h('button', { class: 'button', type: 'button', disabled: true }, '← 上一个任务'),
    next ? h('a', { class: 'button', href: taskHref(next), title: next.task }, '下一个任务 →') : h('button', { class: 'button', type: 'button', disabled: true }, '下一个任务 →'));
  const history = (group.history || []).length ? h('div', { class: 'panel-body' }, h('small', { class: 'muted' }, '被覆盖的早先运行：',
    ...group.history.map((job) => h('a', { class: 'mono', href: taskHref({ job, task: taskName }), text: ' ' + job + ' ' })))) : null;
  const cards = h('div', { class: 'panel-body attempts' }, group.attempts.map((a) => h('a', {
    class: 'attempt', href: taskHref(group) + '/' + encodeURIComponent(a.trial), 'aria-pressed': String(chosen && a.trial === chosen.trial) },
    h('span', {}, `第 ${a.attempt_number} 次 `, badge(a.status, a.cause)),
    h('span', { class: 'sub', text: `${compact(a.total_tokens)} tok · 初始 ${compact(a.initial_input_tokens)} · ${dur(a.elapsed_s)}` }),
    h('span', { class: 'sub', text: `${int(a.turns)} 轮 · ${int(a.tool_calls)} 次工具 · ${attemptScore(a) || '得分 —'}` }))));
  const maxTokens = Math.max(1, ...group.attempts.map((a) => a.total_tokens || 0));
  const maxTime = Math.max(1, ...group.attempts.map((a) => a.elapsed_s || 0));
  const compare = group.attempts.length > 1 ? h('div', { class: 'panel-body split' }, group.attempts.map((a) => h('div', { class: 'split-row' },
    h('span', { text: `第 ${a.attempt_number} 次 · ${STATUS[a.status] || a.status}` }),
    h('div', {}, h('div', { class: 'stack-bar', title: `总 Token ${int(a.total_tokens)}` }, h('span', { class: 't-input', width: (100 * (a.total_tokens || 0) / maxTokens) + '%' })),
      h('div', { class: 'stack-bar mini', title: `用时 ${dur(a.elapsed_s)}` }, h('span', { class: 't-other', width: (100 * (a.elapsed_s || 0) / maxTime) + '%' }))),
    h('span', { class: 'num muted', text: `${compact(a.total_tokens)} · ${dur(a.elapsed_s)}` })))) : null;
  const parts = [panel('各次尝试', `${group.attempts.length} 次 · 通过 ${group.passed} / 有效 ${group.valid}${group.model ? ' · ' + group.model : ''}`, h('div', {}, cards, compare, history), nav)];
  if (chosen) {
    const t = await api(withPrice(`/api/trial?job=${encodeURIComponent(chosenJob)}&trial=${encodeURIComponent(chosen.trial)}`));
    state.live = t.row.status === 'running' || profileActive(b);
    parts.push(...trialBody(t, chosenJob, group.suite));
  } else {
    state.live = profileActive(b);
  }
  return h('div', {}, parts);
}

// A task's attempts in a run a later one replaced, read from that job.
async function historyGroup(b, jobName, taskName) {
  const item = b.items.find((i) => itemRuns(i).includes(jobName));
  if (!item) return null;
  const job = await api(withPrice('/api/job?name=' + encodeURIComponent(jobName)));
  const attempts = (job.rows || []).filter((r) => r.task === taskName).sort((x, y) => (x.attempt_number || 0) - (y.attempt_number || 0));
  if (!attempts.length) return null;
  return { task: taskName, job: jobName, suite: item.suite, suite_name: item.suite_name, model: item.model, attempts,
    passed: attempts.filter((a) => a.status === 'pass').length, valid: attempts.filter((a) => !['invalid', 'running'].includes(a.status)).length, history: [] };
}

// ------------------------------------------------------------ run workbench
const SETUP_STATUS = { running: '进行中', ok: '已就绪', done: '已完成', planned: '将执行', manual: '需要你操作',
  failed: '失败', skipped: '已取消' };
const SETUP_RESULT = { running: '进行中', ready: '已就绪', planned: '预演完成', needs_user: '还有需要你操作的步骤',
  failed: '有步骤失败', interrupted: '已中断' };
const RUN_STATUS = { queued: '等待启动', starting: '准备环境', running: '运行中',
  cancelling: '正在停止', cancelled: '已停止', finished: '运行完成', failed: '执行失败', interrupted: '执行中断' };
const DATASET_STATUS = { running: '准备中', done: '已完成', failed: '失败', interrupted: '已中断' };

const RUNNERS = { 'harbor-registry': 'Harbor 注册表', 'harbor-local': '本地生成数据集' };
// The LLM judge that scores a suite/run: model id and how it is reached.
const judgeText = (j) => '评委 ' + j.model + (j.via === 'metask' ? '（Metask 网关）' : j.via === 'provider' ? '（导入的 Provider）' : j.via === 'host_env' ? '（执行机器环境变量）' : '') + (j.custom_judge ? ' · 自定义评测' : '');

function openRunDialog() {
  if (document.querySelector('.run-dialog[open]')) return;
  const dialog = h('dialog', { class: 'run-dialog', 'aria-label': '创建作业' });
  const content = h('div', { text: '读取中…' });
  const close = h('button', { class: 'button', onclick: () => dialog.close() }, '关闭');
  dialog.append(close, content);
  dialog.oncancel = (event) => { if (dialog.ariaBusy === 'true') event.preventDefault(); };
  document.body.append(dialog);
  dialog.addEventListener('close', () => {
    dialog.remove();
    if (!dialog.returnValue) clearRunDraft();
  }, { once: true });
  dialog.showModal();
  async function refreshForm() {
    if (!dialog.open || close.disabled) return;
    try {
      const config = await api('/api/workbench');
      if (dialog.open && !close.disabled) content.replaceChildren(runForm(config, refreshForm, dialog, close));
    } catch (error) {
      content.textContent = error.message;
    }
  }
  refreshForm();
}

function clearRunDraft() {
  state.runDraft = null;
  state.taskWanted = null;
  state.suitePick = null;
  state.pickBundle = null;
  state.datasetDrafts = null;
  state.datasetJobs = null;
  state.datasetWatching = null;
}

function runForm(c, refreshForm, dialog, close) {
  const suites = c.suites || [];
  const byId = new Map(suites.map((s) => [s.id, s]));
  // Selected suites, in the order picked: id -> {tasks, defaults, selected, error, loaded}.
  if (!state.suitePick) state.suitePick = new Map();
  for (const id of [...state.suitePick.keys()]) if (!byId.has(id)) state.suitePick.delete(id);
  if (!state.suitePick.size && byId.has(c.default_suite)) state.suitePick.set(c.default_suite, null);
  const executorsList = c.executors || [];
  if (!executorsList.some((e) => e.name === state.executor)) state.executor = c.default_executor;
  const selectedExecutor = () => executorsList.find((e) => e.name === state.executor) || { reasons: [], ready: true };
  const comboReasons = (s) => ((s.executors || {})[state.executor] || s).reasons || [];
  const comboReady = (s) => !comboReasons(s).length;
  const form = h('form', { class: 'run-form' });
  const draft = state.runDraft || (state.runDraft = {});
  if (!state.taskWanted) state.taskWanted = new Map();

  const executor = h('select', { name: 'executor', onchange: () => {
    state.executor = executor.value;
    for (const [id, entry] of state.suitePick) {
      if (entry) state.taskWanted.set(id, [...entry.selected]);
      state.suitePick.set(id, null);
      loadTasks(id);
    }
    drawNotes(); drawPicker(); drawBoxes(); syncSubmit();
  } }, executorsList.map((e) => h('option', { value: e.name, selected: e.name === state.executor },
    e.label + (e.ready ? '' : ' · 待配置'))));
  const bundles = c.bundles || [];
  const fixed = Boolean(draft.profile);
  const knownBundle = (id) => bundles.some((b) => b.id === id);
  const chosenBundles = new Set((draft.bundles || [(bundles.find((b) => b.current) || bundles[0] || {}).id]).filter(knownBundle));
  if (knownBundle(state.pickBundle)) { chosenBundles.add(state.pickBundle); state.pickBundle = null; }
  draft.bundles = bundles.filter((b) => chosenBundles.has(b.id)).map((b) => b.id);
  const bundlePills = bundles.map((b) => {
    const pill = h('button', { type: 'button', class: 'pill', 'aria-pressed': String(chosenBundles.has(b.id)), value: b.id,
      title: b.downloaded ? b.label : b.label + ' · 选用后自动下载',
      onclick: () => {
        if (chosenBundles.has(b.id)) chosenBundles.delete(b.id); else chosenBundles.add(b.id);
        pill.setAttribute('aria-pressed', String(chosenBundles.has(b.id)));
        draft.bundles = bundles.filter((x) => chosenBundles.has(x.id)).map((x) => x.id);
        drawHarness(); syncSubmit();
      } },
    h('span', { class: 'mono', text: b.label }),
    b.kind === 'build' ? h('span', { class: 'tag', text: '编译' }) : null,
    b.current ? h('span', { class: 'tag acc', text: '当前' }) : null,
    b.downloaded ? null : h('span', { class: 'tag warn', text: '未下载' }));
    return pill;
  });
  const foldable = (b) => b.kind === 'build' && !b.current && !chosenBundles.has(b.id);
  const buildsToggle = bundles.some((b) => b.kind === 'build' && !b.current) ? h('button', { type: 'button', class: 'pill', onclick: () => {
    state.buildsOpen = !state.buildsOpen;
    foldBuilds();
  } }) : null;
  function foldBuilds() {
    const folded = bundles.filter(foldable).length;
    bundlePills.forEach((pill, i) => { pill.hidden = !state.buildsOpen && foldable(bundles[i]); });
    buildsToggle.hidden = !state.buildsOpen && !folded;
    buildsToggle.setAttribute('aria-expanded', String(Boolean(state.buildsOpen)));
    buildsToggle.textContent = state.buildsOpen ? '收起编译版本 ▴' : `其余 ${folded} 个编译版本 ▾`;
  }
  if (buildsToggle) foldBuilds();
  const bundle = fixed
    ? h('select', { name: 'bundle', disabled: true }, h('option', { text: `${draft.label || '—'}（Profile已冻结）` }))
    : h('div', { class: 'pills', role: 'group', 'aria-label': 'metacodes 版本' }, bundlePills, buildsToggle);
  const harnesses = c.harnesses || [];
  const chosenHarnesses = new Set((draft.harnesses || []).filter((id) => harnesses.some((x) => x.id === id)));
  const harnessVersions = draft.harnessVersions || (draft.harnessVersions = {});
  const versionOf = (id) => (harnessVersions[id] || '').trim();
  const harnessSettings = draft.harnessSettings || (draft.harnessSettings = {});
  const settingsDraft = (x) => harnessSettings[x.id] || (harnessSettings[x.id] = Object.fromEntries(
    (x.settings || []).map((f) => [f.key, f.default === undefined || f.default === null ? '' : String(f.default)])));
  const settingsOf = (x) => Object.fromEntries((x.settings || []).flatMap((f) => {
    const raw = String(settingsDraft(x)[f.key] ?? '').trim();
    if (f.kind === 'tools') return [[f.key, raw]];
    if (raw === '') return f.optional ? [] : [[f.key, null]];
    return [[f.key, f.kind === 'integer' ? Number(raw) : raw]];
  }));
  const settingsIssues = (x) => (x.settings || []).flatMap((f) => {
    const raw = String(settingsDraft(x)[f.key] ?? '').trim();
    if (f.kind !== 'integer' || (raw === '' && f.optional)) return [];
    const n = Number(raw);
    return raw !== '' && Number.isInteger(n) && n >= f.min && n <= f.max ? [] : [`${x.label} 的「${f.label}」需要 ${f.min}–${f.max} 的整数`];
  });
  function settingsField(x, f, enabled) {
    const values = settingsDraft(x);
    const update = (value) => { values[f.key] = value; syncSubmit(); };
    const shown = f.default === undefined ? '' : `默认 ${f.default}`;
    const control = f.kind === 'choice'
      ? h('select', { disabled: !enabled, 'aria-label': `${x.label} 的${f.label}`, onchange: (e) => update(e.target.value) },
        ...(f.optional ? [h('option', { value: '', selected: values[f.key] === '', text: '默认（harness 自己决定）' })] : []),
        ...f.choices.map((c) => h('option', { value: c, selected: values[f.key] === c, text: c })))
      : h('input', { type: f.kind === 'integer' ? 'number' : 'text', disabled: !enabled, value: values[f.key],
        min: f.min, max: f.max, maxlength: f.kind === 'tools' ? 600 : null,
        placeholder: f.kind === 'tools' ? '逗号分隔，留空为不禁用' : (f.optional ? '留空为 harness 默认' : ''),
        'aria-label': `${x.label} 的${f.label}`, oninput: (e) => update(e.target.value) });
    return h('label', { class: 'harness-setting' }, h('span', { text: f.label }), control,
      shown ? h('small', { class: 'muted', text: shown }) : null);
  }
  const harnessRows = h('div', {});
  function drawHarnessRows(releases) {
    harnessRows.replaceChildren(...harnesses.map((x) => {
      const known = (releases || {})[x.id] || {};
      const versions = known.versions || [];
      if (!harnessVersions[x.id] && known.latest) harnessVersions[x.id] = known.latest;
      const listed = versions.includes(versionOf(x.id));
      const custom = h('input', { name: 'harness_version', type: 'text', maxlength: 64, value: listed ? '' : harnessVersions[x.id] || '',
        placeholder: '固定版本，例如 2.1.187', 'aria-label': x.label + ' 的固定版本', hidden: listed, 'data-harness': x.id,
        oninput: () => { harnessVersions[x.id] = custom.value; syncSubmit(); } });
      const pick = h('select', { 'aria-label': x.label + ' 的版本', onchange: () => {
        custom.hidden = pick.value !== '';
        harnessVersions[x.id] = pick.value || custom.value;
        syncSubmit();
      } },
      versions.map((v, i) => h('option', { value: v, selected: v === versionOf(x.id), text: i ? v : v + '（最新）' })),
      h('option', { value: '', selected: !listed, text: '其他版本…' }));
      const check = h('input', { type: 'checkbox', name: 'harnesses', value: x.id, onchange: () => {
        if (check.checked) chosenHarnesses.add(x.id); else chosenHarnesses.delete(x.id);
        draft.harnesses = harnesses.filter((y) => chosenHarnesses.has(y.id)).map((y) => y.id);
        pick.disabled = custom.disabled = !check.checked;
        settings?.querySelectorAll('input, select').forEach((el) => { el.disabled = !check.checked; });
        drawHarness(); syncSubmit();
      } });
      check.checked = chosenHarnesses.has(x.id);
      pick.disabled = custom.disabled = !check.checked;
      const note = !releases ? '读取版本列表…' : known.error;
      const settings = (x.settings || []).length ? h('details', { class: 'harness-settings', open: Boolean(state.harnessSettingsOpen?.[x.id]),
        ontoggle: (e) => { (state.harnessSettingsOpen ||= {})[x.id] = e.target.open; } },
        h('summary', { text: 'Agent 设置' }),
        ...x.settings.map((f) => settingsField(x, f, check.checked))) : null;
      return h('div', { class: 'harness-option' },
        h('label', { class: 'task-option', title: `Harbor 内置，${x.protocol}` }, check, h('span', { text: x.label })),
        h('div', { class: 'harness-version' }, versions.length ? pick : null, custom, note ? h('small', { class: 'muted', text: note }) : null),
        settings);
    }));
  }
  drawHarnessRows(state.harnessReleases);
  if (!state.harnessReleases && harnesses.length && c.can_run) {
    state.harnessRequest = state.harnessRequest || api('/api/harness-versions').then((body) => body.harnesses || {},
      (error) => Object.fromEntries(harnesses.map((x) => [x.id, { error: error.message }])));
    state.harnessRequest.then((releases) => {
      state.harnessRequest = null;
      if (!Object.values(releases).some((x) => x.error)) state.harnessReleases = releases;
      drawHarnessRows(releases); syncSubmit();
    });
  }
  const targets = () => [
    ...bundles.filter((b) => chosenBundles.has(b.id)).map((b) => ({ bundle: b.id })),
    ...harnesses.filter((x) => chosenHarnesses.has(x.id)).map((x) => ({ harness: { name: x.id, version: versionOf(x.id), settings: settingsOf(x) } }))];
  const commitBox = h('div', { class: 'commit-builder', hidden: !state.commitsOpen });
  const commitToggle = h('button', { type: 'button', class: 'button', onclick: () => {
    state.commitsOpen = !state.commitsOpen;
    commitBox.hidden = !state.commitsOpen;
    if (state.commitsOpen && !commitBox.childElementCount) drawCommits();
  } }, '按 commit 编译…');
  const name = h('input', { name: 'name', type: 'text', maxlength: 80, value: draft.name || '', placeholder: '例如：v0.12 · 全部门控',
    oninput: () => { draft.name = name.value; } });
  const picker = h('div', { class: 'suite-picker' });
  const boxes = h('div', { class: 'stack' });
  const models = c.models || [];
  const known = (id) => models.some((m) => m.id === id);
  const modelMissing = (draft.models || []).find((id) => !known(id));
  const chosenModels = new Set((draft.models || []).filter(known));
  if (!chosenModels.size && known(c.default_model)) chosenModels.add(c.default_model);
  const modelChecks = models.map((m) => {
    const check = h('input', { type: 'checkbox', name: 'models', value: m.id, onchange: () => {
      if (check.checked) chosenModels.add(m.id); else chosenModels.delete(m.id);
      draft.models = models.filter((x) => chosenModels.has(x.id)).map((x) => x.id);
      syncSubmit();
    } });
    check.checked = chosenModels.has(m.id);
    return h('label', { class: 'task-option' }, check, h('span', { text: m.label }));
  });
  const model = h('div', { class: 'task-options', role: 'group', 'aria-label': '模型' }, modelChecks);
  const runDefaults = c.defaults || { attempts: 4 };
  const concurrencyNote = '并发数是所有 Profile 共用的全局设置，在 Profiles 页面修改';
  const attempts = h('input', { name: 'attempts', type: 'number', inputmode: 'numeric', 'aria-label': '每题次数', value: draft.attempts ?? runDefaults.attempts, min: 1, max: 5, step: 1, required: true,
    oninput: () => { draft.attempts = attempts.value; } });
  const toLocalInputValue = (date) => {
    const pad = (n) => String(n).padStart(2, '0');
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}`;
  };
  let startMode = draft.startMode === 'scheduled' ? 'scheduled' : 'now';
  const defaultScheduled = () => {
    const d = new Date(Date.now() + 60 * 60 * 1000);
    d.setSeconds(0, 0);
    return toLocalInputValue(d);
  };
  const startAtInput = h('input', { type: 'datetime-local', 'aria-label': '预约开始时间',
    value: draft.startAtLocal || defaultScheduled(),
    oninput: () => { draft.startAtLocal = startAtInput.value; syncSubmit(); } });
  const setScheduledDate = (date) => {
    startMode = 'scheduled';
    draft.startMode = 'scheduled';
    startAtInput.value = toLocalInputValue(date);
    draft.startAtLocal = startAtInput.value;
    syncStartControls();
    syncSubmit();
  };
  const startNowBtn = h('button', { type: 'button', class: 'chip', onclick: () => {
    startMode = 'now'; draft.startMode = 'now'; syncStartControls(); syncSubmit();
  } }, '立即加入队列');
  const startLaterBtn = h('button', { type: 'button', class: 'chip', onclick: () => {
    startMode = 'scheduled'; draft.startMode = 'scheduled';
    if (!startAtInput.value) { startAtInput.value = defaultScheduled(); draft.startAtLocal = startAtInput.value; }
    syncStartControls(); syncSubmit();
  } }, '预约时间开始');
  const startQuickBtns = [
    ['+30 分钟', () => new Date(Date.now() + 30 * 60 * 1000)],
    ['+1 小时', () => new Date(Date.now() + 60 * 60 * 1000)],
    ['今晚 22:00', () => { const d = new Date(); d.setHours(22, 0, 0, 0); if (d.getTime() <= Date.now()) d.setDate(d.getDate() + 1); return d; }],
    ['次日 00:00', () => { const d = new Date(); d.setHours(24, 0, 0, 0); return d; }],
  ];
  if (c.schedule_status?.next_resume_at) {
    startQuickBtns.push(['下次闲时', () => new Date(c.schedule_status.next_resume_at)]);
  }
  const startPickerWrap = h('div', { class: 'run-step-schedule-picker' },
    startAtInput,
    h('div', { class: 'chips' }, startQuickBtns.map(([label, makeDate]) =>
      h('button', { type: 'button', class: 'button sm', onclick: () => setScheduledDate(makeDate()) }, label))));
  function syncStartControls() {
    startNowBtn.setAttribute('aria-pressed', String(startMode === 'now'));
    startLaterBtn.setAttribute('aria-pressed', String(startMode === 'scheduled'));
    startPickerWrap.hidden = startMode !== 'scheduled';
  }
  syncStartControls();
  const featureBoxes = (c.features || []).map((f) => ({ id: f.id, group: f.group,
    input: h('input', { type: 'checkbox', name: 'features', value: f.id, disabled: fixed,
      checked: (draft.features || c.default_features || []).includes(f.id),
      onchange: (event) => {
        const teamwork = f.id === 'teamwork';
        if (event.target.checked) for (const x of featureBoxes) if (x.id !== f.id && (teamwork || x.id === 'teamwork')) x.input.checked = false;
        draft.features = featureBoxes.filter((x) => x.input.checked).map((x) => x.id);
      } }), label: f.label }));
  const featureGroup = (group, title) => {
    const boxes = featureBoxes.filter((f) => f.group === group);
    return boxes.length ? h('div', { class: 'stack' }, h('small', { class: 'muted', text: title }),
      ...boxes.map((f) => h('label', { class: 'check' }, f.input, h('span', { text: f.label }), h('small', { class: 'mono muted', text: f.id })))) : null;
  };
  const features = featureBoxes.length ? h('fieldset', {}, h('legend', { text: fixed ? '高级功能（Profile已固定）' : '高级功能（形式化门控默认开启，Preview 默认关闭）' }),
    featureGroup('formal', 'Lean 形式化门控'), featureGroup('preview', 'Preview 特性')) : '';
  const feedback = h('div', { role: 'status', class: 'form-feedback' });
  const submit = h('button', { type: 'submit', class: 'button primary', disabled: true }, '创建作业');
  const blocked = h('span', { class: 'form-blocked', role: 'status' });
  const facts = h('span', { class: 'form-facts' });

  function setupReasons() {
    return [...(c.global_reasons || []), ...(c.harbor_reasons || []), ...(selectedExecutor().reasons || [])];
  }
  function syncSubmit() {
    const picked = [...state.suitePick.entries()];
    const total = picked.reduce((acc, [, e]) => acc + (e ? e.selected.size : 0), 0);
    const suiteIssues = picked.length ? [] : ['请选择评测集'];
    for (const [id, e] of picked) {
      const s = byId.get(id);
      if (!comboReady(s)) suiteIssues.push(`${s.name} 在当前执行机器上待配置`);
      else if (!e) suiteIssues.push(`${s.name} 正在读取任务列表`);
      else if (e.error && !e.tasks.length) suiteIssues.push(`${s.name} 读取任务失败：${e.error}`);
      else if (!e.selected.size) suiteIssues.push(`${s.name} 还没有选择任务`);
      else if (e.selected.size > s.max_tasks) suiteIssues.push(`${s.name} 已选 ${e.selected.size} 题，超过上限 ${s.max_tasks}`);
    }
    const harnessIssues = [];
    const harnessCount = fixed ? 1 : targets().length;
    if (!fixed) {
      if (!harnessCount) harnessIssues.push(bundles.length ? '请至少选择一个 harness' : '还没有可用的 metacodes 版本');
      if (harnessCount > MAX_TARGETS) harnessIssues.push(`一次最多 ${MAX_TARGETS} 个 harness`);
      for (const x of harnesses) {
        const missing = chosenHarnesses.has(x.id) && !versionOf(x.id);
        harnessRows.querySelector(`input[data-harness="${x.id}"]`)?.classList.toggle('missing', missing);
        if (missing) harnessIssues.push(`填写 ${x.label} 的版本`);
        if (chosenHarnesses.has(x.id)) harnessIssues.push(...settingsIssues(x));
      }
    }
    const modelNames = models.filter((m) => chosenModels.has(m.id)).map((m) => m.label);
    if (executorStep) markStep(executorStep, '', []);
    markStep(harnessStep, fixed ? draft.label || '—' : `已选 ${harnessCount} 个`, harnessIssues);
    markStep(modelStep, modelNames.length > 2 ? `${modelNames.slice(0, 2).join('、')} 等 ${modelNames.length} 个` : modelNames.join('、'),
      modelNames.length ? [] : ['请至少选择一个模型']);
    markStep(suiteStep, `${picked.length} 个评测集 · ${total} 道题`, suiteIssues);
    markStep(attemptStep, `${attempts.value || '?'} 次`, []);
    const startIssues = [];
    let scheduledIso = null;
    if (startMode === 'scheduled') {
      const parsed = startAtInput.value ? new Date(startAtInput.value) : null;
      if (!parsed || Number.isNaN(parsed.getTime())) startIssues.push('请选择预约开始时间');
      else scheduledIso = parsed.toISOString();
    }
    markStep(startStep, scheduledIso ? `预约 ${when(scheduledIso)}` : '立即加入队列', startIssues);
    const reasons = [...(c.can_run ? [] : ['只读模式，不能发起评测']),
      ...steps.filter((s) => s.issues.length).map((s) => `第 ${s.number} 步：${s.issues.join('、')}`)];
    submit.disabled = close.disabled || reasons.length > 0;
    blocked.textContent = reasons.join('；');
    const trials = total * (Number(attempts.value) || 0) * harnessCount * chosenModels.size;
    facts.replaceChildren(...[[harnessCount, ' harness'], [chosenModels.size, ' 个模型'], [picked.length, ' 个评测集'],
      [total, ' 题 × ' + (attempts.value || '?') + ' 次'], ['共 ', trials, ' 次 trial'],
      ...(scheduledIso ? [['预约 ', when(scheduledIso)]] : [])]
      .map((parts) => h('span', {}, ...parts.map((x) => typeof x === 'number' ? h('b', { class: 'num', text: String(x) }) : x))));
  }
  function renderSuiteGroup(cat) {
    const members = suites.filter((s) => s.category === cat.id);
    if (!members.length) return null;
    const scopeTag = cat.scope === 'agent-core'
      ? h('span', { class: 'tag acc', text: '核心支柱' })
      : cat.scope === 'extended-delivery'
        ? h('span', { class: 'tag', text: '扩展域' })
        : h('span', { class: 'tag warn', text: '仅模型基座' });
    const renderCard = (s) => {
      const tags = [];
      if ((s.metrics || []).includes('asr')) tags.push(h('span', { class: 'tag neg', text: 'Utility+ASR' }));
      if (s.legacy) tags.push(h('span', { class: 'tag warn', text: '历史兼容' }));
      else if (s.role) tags.push(h('span', { class: 'tag', text: s.role }));
      if (s.group === 'tau3-bench') tags.push(h('span', { class: 'tag acc', text: 'τ³-Bench' }));
      return h('button', {
        type: 'button', class: 'suite-card' + (s.legacy ? ' legacy' : ''), 'aria-pressed': String(state.suitePick.has(s.id)), 'data-suite': s.id,
        onclick: () => {
          if (state.suitePick.has(s.id)) state.suitePick.delete(s.id); else { state.suitePick.set(s.id, null); loadTasks(s.id); }
          drawPicker(); drawNotes(); drawBoxes(); syncSubmit();
        },
      }, h('span', { class: 'suite-card-head' }, h('span', { class: 'suite-name', text: s.name }), ...tags),
      s.description ? h('span', { class: 'suite-desc', text: s.description }) : null,
      h('span', { class: 'sub', text: (s.task_count === null ? '任务待准备' : s.task_count + ' 题') + ' · ' + (RUNNERS[s.runner] || s.runner) }),
      h('span', { class: 'suite-state ' + (comboReady(s) ? 'ok' : s.available ? 'todo' : 'off'), text: (state.suitePick.has(s.id) ? '已加入 · ' : '') + (comboReady(s) ? '可运行' : s.available ? '待配置' : '尚未接入') }));
    };
    return h('div', { class: members.length > 2 ? 'suite-group wide' : 'suite-group', 'data-category': cat.id, 'data-scope': cat.scope || '' },
      h('div', { class: 'suite-group-head' }, h('b', { text: cat.name }), scopeTag,
        cat.included_in_agent_score === false ? h('span', { class: 'muted', text: '不计入 Agent 核心综合分' }) : null),
      h('div', { class: 'suite-cards' }, members.map(renderCard)));
  }
  function drawPicker() {
    const cats = c.categories || [];
    const primary = cats.filter((cat) => !cat.collapsed);
    const secondary = cats.filter((cat) => cat.collapsed);
    const nodes = [];
    const core = primary.filter((cat) => cat.scope === 'agent-core');
    const extended = primary.filter((cat) => cat.scope !== 'agent-core');
    if (core.length) {
      nodes.push(h('div', { class: 'suite-tier-head', 'data-tier': 'agent-core' },
        h('strong', { text: 'Agent 核心能力支柱' }),
        h('span', { class: 'muted', text: '主视图 · 4 大核心支柱计入 Agent 综合分' })));
      for (const cat of core) {
        const g = renderSuiteGroup(cat);
        if (g) nodes.push(g);
      }
    }
    if (extended.length) {
      nodes.push(h('div', { class: 'suite-tier-head', 'data-tier': 'extended-delivery' },
        h('strong', { text: '扩展域' }),
        h('span', { class: 'muted', text: '端到端场景交付验证，不计入 Agent 核心综合分' })));
      for (const cat of extended) {
        const g = renderSuiteGroup(cat);
        if (g) nodes.push(g);
      }
    }
    if (secondary.length) {
      const secSuites = suites.filter((s) => secondary.some((cat) => cat.id === s.category));
      const pickedSec = secSuites.filter((s) => state.suitePick.has(s.id)).length;
      const open = Boolean(state.baselineExpanded);
      nodes.push(h('div', { class: 'suite-tier-collapsed', 'data-tier': 'model-baseline' },
        h('button', {
          type: 'button', class: 'suite-collapse-toggle', 'aria-expanded': String(open),
          onclick: () => { state.baselineExpanded = !state.baselineExpanded; drawPicker(); },
        },
        h('span', { class: 'suite-collapse-title' },
          h('strong', { text: (open ? '▾ ' : '▸ ') + '模型基座参考（默认折叠）' }),
          h('span', { class: 'tag warn', text: `${secSuites.length} 个基座评测集` }),
          pickedSec ? h('span', { class: 'tag acc', text: `已选 ${pickedSec} 个` }) : null),
        h('span', { class: 'muted', text: '仅用于模型基座体检与横向参考，不计入 Agent 能力综合分' })),
        open ? h('div', { class: 'suite-collapse-body' }, secondary.map(renderSuiteGroup).filter(Boolean)) : null));
    }
    picker.replaceChildren(...nodes);
  }
  state.datasetDrafts = state.datasetDrafts || {};
  state.datasetJobs = state.datasetJobs || {};
  state.datasetWatching = state.datasetWatching || new Map();
  const datasetPanels = new Map();
  let datasetPollTimer = null;
  const datasetDraft = (s) => state.datasetDrafts[s.id] || (state.datasetDrafts[s.id] = {
    path: s.dataset_config?.custom_path || '',
    hfEndpoint: s.dataset_config?.hf_endpoint || '',
    open: false,
    logOpen: false,
    feedback: '',
    feedbackOk: false,
  });
  function scheduleDatasetPoll(delay) {
    if (datasetPollTimer !== null) clearTimeout(datasetPollTimer);
    datasetPollTimer = setTimeout(() => {
      datasetPollTimer = null;
      pollDatasets();
    }, delay);
  }
  async function pollDatasets() {
    if (!c.can_run || !dialog.open || !form.isConnected) return;
    let jobs = {};
    try {
      jobs = (await api('/api/datasets')).datasets || {};
    } catch (_) {
      return;
    }
    if (!dialog.open || !form.isConnected) return;
    state.datasetJobs = jobs;
    let anyRunning = false;
    const finished = [];
    for (const [id, job] of Object.entries(jobs)) {
      if (job && job.status === 'running') {
        anyRunning = true;
        state.datasetWatching.set(id, job.id);
      } else if (job && state.datasetWatching.get(id) === job.id) {
        state.datasetWatching.delete(id);
        if (job.status === 'done') finished.push(id);
      } else if (state.datasetWatching.has(id)) {
        anyRunning = true;
      }
    }
    for (const id of state.datasetWatching.keys()) {
      if (!jobs[id]) anyRunning = true;
    }
    for (const panel of datasetPanels.values()) panel.sync();
    if (finished.length) {
      for (const id of finished) {
        if (state.datasetDrafts[id]) {
          state.datasetDrafts[id].feedback = '';
          state.datasetDrafts[id].feedbackOk = false;
          state.datasetDrafts[id].path = '';
        }
        if (state.suitePick.has(id)) state.suitePick.set(id, null);
      }
      await refreshForm();
      return;
    }
    if (anyRunning) scheduleDatasetPoll(1500);
  }
  function datasetControl(s, collapsible) {
    const cfg = s.dataset_config || {};
    const d = datasetDraft(s);
    const metaText = cfg.configured
      ? `当前目录（自定义）：${cfg.path}`
      : (cfg.path ? `当前目录（默认）：${cfg.path}` : '本地数据集目录');
    if (!c.can_run) {
      const readonlyNote = h('div', { class: 'dataset-meta', text: `${metaText} · 只读模式，无法在页面准备或修改目录` });
      return collapsible ? h('details', { class: 'dataset-manage' }, h('summary', { text: metaText }), h('div', { class: 'dataset-manage-body' }, readonlyNote))
        : h('div', { class: 'dataset-setup' }, readonlyNote);
    }
    const localOnly = cfg.mode === 'local';
    const prepareLabel = localOnly ? '一键生成本地数据集' : '一键准备 / 下载数据集';
    const runningLabel = localOnly ? '生成中…' : '准备中…';
    const feedbackEl = h('div', { class: d.feedback ? ('result ' + (d.feedbackOk ? 'ok' : 'bad')) : 'result', role: 'status', text: d.feedback || '' });
    const jobSlot = h('div', { class: 'dataset-job' });
    const tokenInput = cfg.requires_hf_token ? h('input', {
      type: 'password',
      autocomplete: 'off',
      spellcheck: false,
      placeholder: cfg.hf_token_configured ? '服务已配置 HF_TOKEN（留空沿用，或填临时 Token）' : '输入本次下载用 HF_TOKEN（仅本次生效，不保存）',
      'aria-label': s.name + ' 临时 HF_TOKEN',
    }) : null;
    const endpointInput = cfg.supports_hf_endpoint ? h('input', {
      type: 'text',
      value: d.hfEndpoint || '',
      placeholder: cfg.hf_endpoint || '可选 HF_ENDPOINT 镜像，例如 https://hf-mirror.com',
      'aria-label': s.name + ' HF_ENDPOINT 镜像地址',
      oninput: () => { d.hfEndpoint = endpointInput.value; },
    }) : null;
    const pathInput = h('input', {
      type: 'text',
      value: d.path || '',
      placeholder: `已有本地目录绝对路径，例如 ${cfg.default_path || '/path/to/' + s.id}`,
      'aria-label': s.name + ' 本地数据集目录',
      oninput: () => { d.path = pathInput.value; },
    });
    const prepareBtn = h('button', { type: 'button', class: collapsible ? 'button' : 'button primary' }, prepareLabel);
    const saveBtn = h('button', { type: 'button', class: 'button' }, '保存目录');
    const clearBtn = cfg.configured ? h('button', { type: 'button', class: 'button' }, '恢复默认目录') : null;
    const controls = {
      busy: false,
      sync() {
        const job = state.datasetJobs[s.id];
        const running = Boolean(job && job.status === 'running');
        const locked = running || controls.busy;
        prepareBtn.disabled = locked;
        prepareBtn.textContent = running ? runningLabel : prepareLabel;
        saveBtn.disabled = locked;
        if (clearBtn) clearBtn.disabled = locked;
        if (!job) {
          jobSlot.replaceChildren();
          return;
        }
        const summary = job.status === 'running'
          ? '正在后台准备数据集，完成后自动刷新任务列表…'
          : job.status === 'done'
            ? (job.task_count ? `准备完成：${job.task_count} 道任务` : '准备完成')
            : job.status === 'failed'
              ? (job.error || '准备失败')
              : '准备任务已中断，可重新点击准备';
        const logNode = (job.log || []).length ? h('details', {
          class: 'setup-step dataset-log',
          open: Boolean(d.logOpen),
          ontoggle: (e) => { d.logOpen = e.target.open; },
        }, h('summary', { text: `准备日志（${job.log.length} 行）` }), h('pre', { class: 'muted', text: job.log.join('\n') })) : null;
        jobSlot.replaceChildren(
          h('div', { class: 'dataset-job-head' },
            h('span', { class: 'setup-status s-' + job.status, text: DATASET_STATUS[job.status] || job.status }),
            h('span', { class: job.status === 'failed' ? 'result bad' : 'muted', text: summary })),
          logNode);
      },
    };
    prepareBtn.addEventListener('click', async () => {
      const payload = { suite: s.id };
      if (tokenInput) {
        const token = tokenInput.value.trim();
        if (token) payload.hf_token = token;
        tokenInput.value = '';
      }
      if (endpointInput) {
        const ep = endpointInput.value.trim();
        if (ep) payload.hf_endpoint = ep;
      }
      controls.busy = true;
      d.feedback = '';
      d.feedbackOk = false;
      feedbackEl.textContent = '';
      controls.sync();
      try {
        const started = await api('/api/datasets/prepare', payload);
        state.datasetJobs[s.id] = started;
        state.datasetWatching.set(s.id, started.id);
        controls.busy = false;
        controls.sync();
        scheduleDatasetPoll(400);
      } catch (error) {
        controls.busy = false;
        controls.sync();
        d.feedback = error.message;
        d.feedbackOk = false;
        feedbackEl.className = 'result bad';
        feedbackEl.textContent = error.message;
      }
    });
    async function submitDir(rawPath) {
      controls.busy = true;
      d.feedback = '';
      d.feedbackOk = false;
      feedbackEl.textContent = '';
      controls.sync();
      try {
        const res = await api('/api/datasets/config', { suite: s.id, path: rawPath });
        d.path = res.configured ? res.dataset_path : '';
        d.feedback = res.configured
          ? `已保存本地目录（${res.task_count ?? 0} 道任务）`
          : (res.task_count ? `已恢复默认目录（${res.task_count} 道任务）` : '已恢复默认目录');
        d.feedbackOk = true;
        if (state.suitePick.has(s.id)) state.suitePick.set(s.id, null);
        await refreshForm();
      } catch (error) {
        controls.busy = false;
        controls.sync();
        d.feedback = error.message;
        d.feedbackOk = false;
        feedbackEl.className = 'result bad';
        feedbackEl.textContent = error.message;
      }
    }
    saveBtn.addEventListener('click', () => {
      const target = pathInput.value.trim();
      if (!target) {
        d.feedback = '请填写本地数据集目录的绝对路径';
        d.feedbackOk = false;
        feedbackEl.className = 'result bad';
        feedbackEl.textContent = d.feedback;
        return;
      }
      submitDir(target);
    });
    if (clearBtn) clearBtn.addEventListener('click', () => submitDir(''));
    const rows = [
      collapsible ? null : h('div', { class: 'dataset-meta', text: metaText }),
      cfg.requires_hf_token ? h('div', { class: 'dataset-meta' },
        '受限数据集：需先在 Hugging Face 同意条款（非商业用途），再提供 HF_TOKEN：',
        cfg.terms_url ? h('a', { href: cfg.terms_url, target: '_blank', rel: 'noopener noreferrer', text: cfg.terms_url }) : null) : null,
      h('div', { class: 'dataset-row' }, prepareBtn, tokenInput, endpointInput),
      h('div', { class: 'dataset-row' }, pathInput, saveBtn, clearBtn),
      feedbackEl,
      jobSlot,
    ];
    datasetPanels.set(s.id, controls);
    controls.sync();
    if (collapsible) {
      const open = Boolean(d.open || d.feedback || state.datasetJobs[s.id]?.status === 'running');
      return h('details', {
        class: 'dataset-manage',
        open,
        ontoggle: (e) => { d.open = e.target.open; },
      }, h('summary', { text: `${metaText} · 管理目录 / 重新准备` }), h('div', { class: 'dataset-manage-body' }, ...rows));
    }
    return h('div', { class: 'dataset-setup' }, ...rows);
  }
  function judgeControl(s) {
    const choices = c.judge_models || [];
    const cfg = s.judge_config;
    const current = s.judge?.via === 'metask' ? 'metask/' + s.judge.model : s.judge?.model;
    const selected = cfg.model ? (current || cfg.model) : '';
    const missing = current && s.judge?.via !== 'host_env' && !choices.some((m) => m.id === current);
    const select = h('select', { 'aria-label': s.name + ' 评委模型', disabled: !c.can_run },
      h('option', { value: '', text: '使用默认设置' }),
      selected && !choices.some((m) => m.id === selected) ? h('option', { value: selected, disabled: true, text: selected }) : null,
      choices.map((m) => h('option', { value: m.id, text: m.label })));
    select.value = selected;
    const feedback = h('div', { role: 'status', class: 'dataset-meta',
      text: missing ? '当前模型未在评委目录中列出，请选择可用评委。' : '' });
    const save = h('button', { type: 'button', class: 'button', disabled: true, onclick: async () => {
      save.disabled = select.disabled = true;
      try {
        await api('/api/judges/config', { suite: s.id, model: select.value || null });
        await refreshForm();
      } catch (error) {
        feedback.textContent = error.message;
        save.disabled = select.disabled = false;
      }
    } }, '保存评委');
    select.addEventListener('change', () => { save.disabled = select.value === selected; });
    return h('div', { class: 'dataset-setup' },
      h('div', { class: 'dataset-row' }, h('label', {}, '评委模型 ', select), save),
      h('div', { class: 'dataset-meta', text: s.judge ? judgeText(s.judge) : '尚未配置评委' }),
      cfg.published_model ? h('div', { class: 'dataset-meta', text: '官方评委为 ' + cfg.published_model + '。选择其他模型将记为自定义评测。' }) : null,
      feedback);
  }
  function suiteBox(s, entry) {
    const seen = new Set(setupReasons());
    const reasons = [];
    for (const text of comboReasons(s)) {
      if (!seen.has(text)) {
        seen.add(text);
        reasons.push(text);
      }
    }
    const remove = h('button', { type: 'button', class: 'button', onclick: () => { state.suitePick.delete(s.id); drawPicker(); drawBoxes(); syncSubmit(); } }, '移出');
    const head = h('div', { class: 'suite-box-head' }, h('span', { class: 'muted', text: s.description || '' }), remove);
    const box = h('fieldset', {}, h('legend', { text: `${s.name} · ${(c.categories || []).find((x) => x.id === s.category)?.name || ''}` }), head,
      reasons.length ? h('div', { class: 'callout' }, reasons.map((text) => h('p', { text }))) : null);
    if (s.judge_config) box.append(judgeControl(s));
    const localDataset = s.runner === 'harbor-local' && s.available;
    const datasetReady = (s.task_count !== null && s.task_count !== undefined && s.task_count > 0) || Boolean(entry && Array.isArray(entry.tasks) && entry.tasks.length);
    if (localDataset && !datasetReady) box.append(datasetControl(s, false));
    if (!entry) { box.append(h('div', { class: 'empty', text: '读取任务列表…' })); return box; }
    if (!entry.tasks.length) {
      if (entry.error && !seen.has(entry.error)) box.append(h('div', { class: 'empty', text: entry.error }));
      else if (!reasons.length && !localDataset) box.append(h('div', { class: 'empty', text: '该评测集暂无可选任务' }));
      return box;
    }
    if (localDataset) box.append(datasetControl(s, true));
    if (entry.missing) box.append(h('div', { class: 'callout', text: `${draft.from ? '上次运行' : '之前选'}的 ${entry.missing} 道题不在当前执行机器的任务列表里，已略过。` }));
    const list = h('div', { class: 'task-options' });
    const search = h('input', { type: 'search', placeholder: `搜索 ${entry.tasks.length} 道任务`, 'aria-label': '搜索 ' + s.name + ' 的任务' });
    const count = h('span', { class: 'muted num' });
    const random = h('input', { type: 'number', min: 1, max: Math.min(s.max_tasks, entry.tasks.length), value: Math.min(10, s.max_tasks, entry.tasks.length), 'aria-label': '随机题数' });
    const choose = (names) => { entry.selected.clear(); for (const n of names) entry.selected.add(n); drawList(); };
    function drawList() {
      const q = search.value.trim().toLowerCase();
      const visible = q ? entry.tasks.filter((t) => t.toLowerCase().includes(q)) : entry.tasks;
      list.replaceChildren(...visible.map((task) => {
        const check = h('input', { type: 'checkbox', value: task, onchange: (e) => { e.target.checked ? entry.selected.add(task) : entry.selected.delete(task); count.textContent = `已选 ${entry.selected.size} / 上限 ${s.max_tasks}`; syncSubmit(); } });
        check.checked = entry.selected.has(task);
        return h('label', { class: 'task-option' }, check, h('span', { class: 'mono', text: task }));
      }));
      count.textContent = `已选 ${entry.selected.size} / 上限 ${s.max_tasks}`;
      syncSubmit();
    }
    search.addEventListener('input', drawList);
    box.append(h('div', { class: 'task-tools' }, search,
      entry.defaults.length ? h('button', { type: 'button', class: 'button', onclick: () => choose(entry.defaults) }, `推荐样例（${entry.defaults.length}）`) : null,
      entry.tasks.length <= s.max_tasks ? h('button', { type: 'button', class: 'button', onclick: () => choose(entry.tasks) }, `全部（${entry.tasks.length}）`) : null,
      h('span', { class: 'task-random' }, '随机', random, '题',
        h('button', { type: 'button', class: 'button', onclick: () => {
          const n = Math.max(1, Math.min(Number(random.value) || 1, s.max_tasks, entry.tasks.length));
          const pool = [...entry.tasks];
          for (let i = pool.length - 1; i > 0; i--) { const j = Math.floor(Math.random() * (i + 1)); [pool[i], pool[j]] = [pool[j], pool[i]]; }
          choose(pool.slice(0, n));
        } }, '抽取')),
      h('button', { type: 'button', class: 'button', onclick: () => choose([]) }, '清空'), count),
      list);
    drawList();
    return box;
  }
  function drawBoxes() {
    datasetPanels.clear();
    boxes.replaceChildren(...(state.suitePick.size ? [...state.suitePick.entries()].map(([id, entry]) => suiteBox(byId.get(id), entry))
      : [h('div', { class: 'empty', text: '选择评测集' })]));
  }
  async function loadTasks(id) {
    const wanted = state.executor;
    // Beside the shared task lists, so a form drawn again keeps counting.
    state.taskTickets = state.taskTickets || new Map();
    const ticket = (state.taskTickets.get(id) || 0) + 1;
    state.taskTickets.set(id, ticket);
    let entry = { tasks: [], defaults: [], selected: new Set(), error: null };
    try {
      const body = await api('/api/suite?id=' + encodeURIComponent(id) + '&executor=' + encodeURIComponent(wanted || ''));
      const tasks = body.tasks || [];
      const kept = state.taskWanted.get(id);
      const selected = kept ? kept.filter((t) => tasks.includes(t)) : body.default_tasks || [];
      entry = { tasks, defaults: body.default_tasks || [], selected: new Set(selected), error: body.error || null,
        missing: kept ? kept.length - selected.length : 0 };
    } catch (e) { entry.error = e.message; }
    // Only the suite's latest request counts: an older one may be for another
    // executor, or for this one before a switch away and back.
    if (dialog.open && state.suitePick?.has(id) && state.taskTickets.get(id) === ticket) {
      if (!entry.error) state.taskWanted.delete(id);
      state.suitePick.set(id, entry); drawBoxes(); syncSubmit();
    }
  }
  attempts.addEventListener('input', syncSubmit);

  if (draft.from) {
    const notes = [`在Profile「${draft.from}」上运行`];
    if (modelMissing) notes.push(`上次的模型 ${modelMissing} 当前不可用，请重新选择。`);
    form.append(h('div', { class: 'callout' }, notes.map((text) => h('p', { text })),
      h('button', { type: 'button', class: 'button', onclick: () => {
        clearRunDraft(); refreshForm();
      } }, '改为新的Profile')));
  }
  const harnessField = fixed
    ? h('label', { class: 'field' }, h('span', { text: '版本' }), bundle)
    : h('div', { class: 'harness-grid' },
      h('div', { class: 'harness-box' }, h('div', { class: 'harness-box-head' }, h('small', { class: 'muted', text: 'MetaCodes 版本' }),
        c.can_run ? commitToggle : null),
      bundles.length ? bundle : h('small', { text: '还没有可用的 Linux 发行包，请先运行一键配置。' })),
      harnesses.length ? h('div', { class: 'harness-box' }, h('small', { class: 'muted', text: '其他 harness · Harbor 在任务容器里安装填写的版本，模型请求同样经本机凭据代理' }),
        harnessRows) : null);
  const nameField = fixed ? null : h('label', { class: 'field' }, h('span', { text: 'Profile名称（可选）' }), name);
  const featuresBox = h('div', {}, features);
  function drawHarness() {
    featuresBox.hidden = fixed ? Boolean(draft.fixedHarness) : !chosenBundles.size;
    if (nameField) nameField.hidden = targets().length > 1;
    commitBox.hidden = !state.commitsOpen;
  }
  let stepCount = 0;
  function runStep(title, hint, ...body) {
    const number = ++stepCount;
    const summary = h('span', { class: 'run-step-summary' });
    const node = h('section', { class: 'run-step', 'aria-label': title },
      h('span', { class: 'run-step-number', text: String(number) }),
      h('div', { class: 'run-step-main' },
        h('div', { class: 'run-step-head' }, h('b', { text: title }), hint ? h('small', { class: 'muted', text: hint }) : null, summary),
        ...body));
    return { number, node, summary, issues: [] };
  }
  function markStep(step, text, issues) {
    step.summary.textContent = [text, issues.length ? `还差 ${issues.length} 项` : ''].filter(Boolean).join(' · ');
    step.node.dataset.state = issues.length ? 'todo' : 'ok';
    step.issues = issues;
  }
  const executorStep = executorsList.length ? runStep('执行机器', '', executor) : null;
  const harnessStep = runStep('Harness', fixed ? '' : '可多选，每个各建一个 Profile，跑同一组题和模型',
    harnessField, nameField, fixed ? null : commitBox, featuresBox);
  const modelStep = runStep('模型', '可多选，每个评测集按每个模型各跑一次', model,
    h('div', { class: 'run-step-notes' },
      h('small', { text: c.authentication?.label || '使用执行服务上配置的 Provider 和凭证' }),
      h('small', {}, c.providers?.models ? `另有 ${c.providers.count} 个导入的 Provider · ${c.providers.models} 个模型 · ` : '',
        link('#/settings/providers', '配置模型 Provider')),
      c.account_summary ? h('small', { text: `${c.account_summary.available_groups} / ${c.account_summary.groups} 个模型组可用 · ${c.account_summary.models} 个模型` }) : null,
      c.reasoning_effort ? h('small', { text: '推理强度：' + c.reasoning_effort }) : null));
  const suiteStep = runStep('评测集与题目', '可多选', picker, boxes);
  const attemptStep = runStep('每题次数', concurrencyNote, h('div', { class: 'run-step-attempts' }, attempts));
  const scheduleHint = c.schedule_status?.mode === 'window_paused' && c.schedule_status.next_resume_at
    ? `当前为忙时暂停，立即加入队列的任务将在下次闲时（${when(c.schedule_status.next_resume_at)}）自动启动`
    : '可立即排队，或预约在指定时间再开始执行（仍受全局暂停与闲时计划约束）';
  const startStep = runStep('开始时间', scheduleHint,
    h('div', { class: 'run-step-schedule' },
      h('div', { class: 'chips', role: 'group', 'aria-label': '开始方式' }, startNowBtn, startLaterBtn),
      startPickerWrap));
  const steps = [executorStep, harnessStep, modelStep, suiteStep, attemptStep, startStep].filter(Boolean);
  form.append(...steps.map((s) => s.node),
    h('div', { class: 'form-submit' }, facts, blocked, feedback, submit));
  drawHarness();
  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    if (close.disabled) return;
    close.disabled = true;
    dialog.ariaBusy = 'true';
    form.inert = true;
    submit.disabled = true;
    feedback.textContent = fixed || !chosenBundles.size ? '正在排队…' : '正在冻结 metacodes 版本并排队…';
    try {
      const picked = models.filter((m) => chosenModels.has(m.id)).map((m) => m.id);
      const request = { ...(picked.length > 1 ? { models: picked } : { model: picked[0] }), attempts: Number(attempts.value),
        items: [...state.suitePick.entries()].map(([id, entry]) => ({ suite: id, tasks: entry.tasks.filter((t) => entry.selected.has(t)) })) };
      if (startMode === 'scheduled' && startAtInput.value) {
        const parsed = new Date(startAtInput.value);
        if (!Number.isNaN(parsed.getTime())) request.start_at = parsed.toISOString();
      }
      const chosen = targets();
      const chosenFeatures = featureBoxes.filter((f) => f.input.checked).map((f) => f.id);
      if (fixed) request.profile = draft.profile;
      else if (chosen.length > 1) {
        request.targets = chosen;
        if (chosenBundles.size) request.features = chosenFeatures;
      } else {
        if (name.value.trim()) request.name = name.value.trim();
        if (chosen[0].harness) request.harness = chosen[0].harness;
        else {
          request.bundle = chosen[0].bundle;
          request.features = chosenFeatures;
        }
      }
      if (executorsList.length) request.executor = executor.value;
      const result = await api('/api/profiles/run', request);
      dialog.close();
      state.pendingScroll = null;
      const next = result.submission ? '#/batch/' + encodeURIComponent(result.submission) : profileJobsHref(result);
      if (location.hash === next) render();
      else location.hash = next;
    } catch (error) {
      close.disabled = false;
      dialog.ariaBusy = 'false';
      form.inert = false;
      feedback.textContent = error.message;
      syncSubmit();
    }
  });
  const callout = h('div', { class: 'callout' });
  const setupBox = h('div', {});
  function drawNotes() {
    const reasons = setupReasons();
    const notes = [...reasons, ...(c.warnings || [])];
    if (!suites.length) notes.push(...(c.reasons || []));
    if (!c.can_run) notes.push('只读模式，不能发起评测');
    const actions = [];
    if (c.can_run && reasons.length) {
      actions.push(h('button', { type: 'button', class: 'button primary', onclick: () => startSetup(false) }, '一键配置'),
        h('button', { type: 'button', class: 'button', onclick: () => startSetup(true) }, '预演（不修改）'));
    }
    if (c.can_run && c.login?.available && !c.login?.signed_in) {
      actions.push(link('#/settings/login', '前往系统配置登录 Metask'));
    }
    callout.hidden = !notes.length && !actions.length;
    callout.replaceChildren(...notes.map((text) => h('p', { text })),
      actions.length ? h('div', { class: 'header-actions setup-actions' }, actions) : '');
  }
  async function startSetup(dryRun) {
    try {
      await api('/api/setup', { executor: state.executor, dry_run: dryRun });
      state.setupWatch = true;
      await drawSetup();
    } catch (error) { setupBox.replaceChildren(h('div', { class: 'callout', text: error.message })); }
  }
  async function drawSetup() {
    if (!c.can_run) return;
    let latest = null;
    try { latest = (await api('/api/setup')).setup; } catch (_) { return; }
    const parts = [];
    if (latest) {
      const rows = (latest.steps || []).map((step) => h('details', { class: 'setup-step', 'data-key': 'setup-' + step.id },
        h('summary', {}, h('span', { class: 'setup-status s-' + step.status, text: SETUP_STATUS[step.status] || step.status }),
          h('b', { text: step.title }), h('span', { class: 'muted', text: step.detail || '' })),
        step.command ? h('p', { class: 'mono', text: '请运行：' + step.command }) : null,
        (step.commands || []).length ? h('pre', { text: step.commands.map((x) => (x.executed ? '$ ' : '将执行 ') + x.command).join('\n') }) : null,
        (step.log || []).length ? h('pre', { class: 'muted', text: step.log.join('\n') }) : null));
      parts.push(panel('一键配置 · ' + latest.executor, (latest.dry_run ? '预演 · ' : '') + (SETUP_RESULT[latest.status] || latest.status),
        h('div', { class: 'panel-body' }, rows.length ? rows : h('p', { class: 'muted', text: '正在检查…' }))));
    }
    const open = new Set([...setupBox.querySelectorAll('details[open]')].map((d) => d.dataset.key));
    setupBox.replaceChildren(...parts);
    for (const d of setupBox.querySelectorAll('details')) if (open.has(d.dataset.key)) d.open = true;
    const active = latest && latest.status === 'running';
    if (active && dialog.open) { state.setupWatch = true; setTimeout(drawSetup, 2000); }
    else if (state.setupWatch && !active) { state.setupWatch = false; setTimeout(refreshForm, 500); }
  }
  // Any commit of the source repository, picked by its time, built on the
  // selected executor's node and then offered as a version like any other.
  const until = h('input', { type: 'date', value: state.commitUntil || '', 'aria-label': '截止日期' });
  const branch = h('input', { type: 'text', value: state.commitRef || 'main', maxlength: 200, 'aria-label': '分支' });
  const refInput = h('input', { type: 'text', maxlength: 200, placeholder: '提交编号、分支或 tag', 'aria-label': '直接编译的 git 版本' });
  const commitList = h('div', { class: 'table-scroll commit-list' });
  const buildState = h('div', {});
  async function drawCommits() {
    state.commitUntil = until.value; state.commitRef = branch.value.trim() || 'main';
    commitList.replaceChildren(h('div', { class: 'empty', text: '读取提交历史…' }));
    let body;
    try {
      body = await api('/api/commits?ref=' + encodeURIComponent(state.commitRef) + (until.value ? '&until=' + encodeURIComponent(until.value) : ''));
    } catch (error) { commitList.replaceChildren(h('div', { class: 'callout', text: error.message })); return; }
    if (!body.commits.length) { commitList.replaceChildren(h('div', { class: 'empty', text: '这个时间之前没有提交' })); return; }
    commitList.replaceChildren(h('table', {}, h('thead', {}, h('tr', {}, h('th', { text: '提交时间' }), h('th', { text: '提交' }),
      h('th', { text: '说明' }), h('th', { text: '作者' }), h('th', {}))),
    h('tbody', {}, body.commits.map((x) => h('tr', {},
      h('td', { class: 'num', text: new Date(x.committed_at).toLocaleString('zh-CN', { hour12: false }) }),
      h('td', { class: 'mono', text: x.commit.slice(0, 10) }), h('td', { text: x.subject }), h('td', { text: x.author }),
      h('td', {}, x.bundle
        ? h('button', { type: 'button', class: 'button', onclick: () => { state.pickBundle = x.bundle; refreshForm(); } }, '已编译 · 选用')
        : h('button', { type: 'button', class: 'button', onclick: () => startBuild(x.commit) }, '编译')))))));
  }
  async function startBuild(ref) {
    try {
      await api('/api/build', { ref, executor: state.executor });
      await drawBuild();
    } catch (error) { buildState.replaceChildren(h('div', { class: 'callout', text: error.message })); }
  }
  async function drawBuild() {
    let latest = null;
    try { latest = (await api('/api/build')).build; } catch (_) { return; }
    if (!latest) { buildState.replaceChildren(); return; }
    const running = latest.status === 'running';
    const title = { running: '编译中', done: '已完成', failed: '失败', cancelled: '已取消', interrupted: '已中断' }[latest.status] || latest.status;
    const cancel = running ? h('button', { type: 'button', class: 'button', onclick: async () => {
      try { await api('/api/build/cancel', {}); } catch (error) { buildState.append(h('div', { class: 'callout', text: error.message })); }
    } }, '取消编译') : null;
    buildState.replaceChildren(h('div', { class: 'setup-step' },
      h('p', {}, h('b', { text: `${title} · ${latest.ref}` }), h('span', { class: 'muted', text: ` · 在 ${latest.executor} 上编译` }),
        latest.error ? h('span', { text: ' · ' + latest.error }) : null, ' ', cancel,
        latest.status === 'done' && latest.bundle ? h('button', { type: 'button', class: 'button', onclick: () => { state.pickBundle = latest.bundle; refreshForm(); } }, '选用这个版本') : null),
      (latest.log || []).length ? h('pre', { class: 'muted', text: latest.log.join('\n') }) : null));
    if (running && dialog.open && commitBox.isConnected) setTimeout(drawBuild, 2000);
    else if (state.buildWatch === latest.id && latest.status === 'done') { state.buildWatch = null; state.pickBundle = latest.bundle; setTimeout(refreshForm, 300); }
    if (running) state.buildWatch = latest.id;
  }
  commitBox.append(
    h('div', { class: 'task-tools' }, h('span', { text: '分支' }), branch, h('span', { text: '截止到' }), until,
      h('button', { type: 'button', class: 'button', onclick: drawCommits }, '查询'),
      refInput, h('button', { type: 'button', class: 'button', onclick: () => { if (refInput.value.trim()) startBuild(refInput.value.trim()); } }, '编译这个版本')),
    buildState, commitList);
  if (c.can_run && state.commitsOpen) drawCommits();
  if (c.can_run) drawBuild();

  drawPicker();
  drawNotes();
  drawBoxes();
  for (const [id, entry] of state.suitePick) if (!entry) loadTasks(id);
  drawSetup();
  if (c.can_run) scheduleDatasetPoll(0);
  syncSubmit();
  const groupRows = (c.account_groups || []).map((g) => h('tr', {},
    h('td', { text: g.name }), h('td', { text: g.configured ? '已有账号 Key' : '尚未配置 Key' })));
  const groupTable = h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, h('th', {}, '模型组'), h('th', {}, '凭证状态'))), h('tbody', {}, groupRows)));
  const groups = groupRows.length ? panel('账号可选模型组', `${groupRows.length} 个`,
    h('div', { class: 'panel-body' },
      groupTable)) : null;
  return h('div', {}, callout, setupBox,
    panel('作业配置', null, form), groups);
}

async function renderRun(name) {
  const endpoint = '/api/run?name=' + encodeURIComponent(name);
  const run = await api(endpoint);
  let results;
  if (run.result_owner) {
    const view = run.worker_summary?.view;
    results = view ? panel('评测结果', run.result_owner, h('div', { class: 'panel-body' },
      outcomeBar(view.summary.counts, view.summary.trials, true), legend(view.summary.counts),
      link('#/job/' + encodeURIComponent(name), '查看评测详情'))) : null;
  } else {
    try { results = await renderJob(name); } catch (_) { results = h('div', { class: 'empty', text: '等待 Harbor 创建评测记录' }); }
  }
  state.live = ['queued', 'starting', 'running', 'cancelling'].includes(run.status);
  navCurrent('overview');
  $('#title').textContent = RUN_STATUS[run.status] || run.status;
  crumbs([{ text: 'Profiles', href: '#/' }, { text: name }]);
  const url = location.origin + '/#/run/' + encodeURIComponent(name);
  const stop = state.live ? h('button', { type: 'button', class: 'button', onclick: async (event) => {
    event.currentTarget.disabled = true;
    try { await api('/api/cancel', { name }); state.countdown = 1; }
    catch (error) { event.currentTarget.disabled = false; setConnection(false, error.message); }
  } }, '停止评测') : null;
  const copy = h('button', { type: 'button', class: 'button', onclick: async (event) => {
    try { await navigator.clipboard.writeText(url); event.currentTarget.textContent = '链接已复制'; }
    catch (_) { event.currentTarget.textContent = '请复制下方链接'; }
  } }, '复制结果链接');
  const summary = h('div', { class: 'panel-body run-state' },
    h('p', { text: `${run.suite_name ? run.suite_name + ' · ' : ''}${run.model} · ${run.tasks.length} 道题 × ${run.attempts} 次 · ${concurrencyText(run.concurrency, run.auto_concurrency, run.live_concurrency)}${run.judge ? ' · ' + judgeText(run.judge) : ''}` }),
    run.error ? h('p', { class: 'muted', text: run.error }) : null,
    h('a', { class: 'mono', href: url, text: url }));
  const logText = h('pre', { text: run.log || '正在准备执行环境…' });
  const log = h('details', { class: 'panel', 'data-key': 'runlog', ontoggle: async (event) => {
    if (!event.currentTarget.open || !run.result_owner) return;
    try {
      const detail = await api(endpoint + '&log=1');
      logText.textContent = [detail.log, detail.log_error].filter(Boolean).join('\n') || '暂无执行日志';
    } catch (error) { logText.textContent = [run.log, error.message].filter(Boolean).join('\n'); }
  } }, h('summary', { text: '执行日志' }), logText);
  return h('div', {}, panel('运行状态', RUN_STATUS[run.status], summary, h('div', { class: 'header-actions' }, copy, stop)), log, results);
}

// ------------------------------------------------------------ job
const COLUMNS = [
  ['task', '任务', (r) => r.task],
  ['status', '结局', (r) => ORDER.indexOf(r.status)],
  ['reward', 'reward', (r) => r.reward ?? -1],
  ['tests', '测试', (r) => r.tests ? r.tests.passed / Math.max(1, r.tests.total) : -1],
  ['stop_reason', '停止原因', (r) => r.stop_reason || ''],
  ['turns', '轮数', (r) => r.turns ?? -1],
  ['tool_calls', '工具调用', (r) => r.tool_calls ?? -1],
  ['tool_success_rate', '工具成功', (r) => r.tool_success_rate ?? -1],
  ['redundant_tool_call_rate', '重复率', (r) => r.redundant_tool_call_rate ?? -1],
  ['total_tokens', '任务总 Token', (r) => r.total_tokens ?? -1],
  ['initial_input_tokens', '初始 Token', (r) => r.initial_input_tokens ?? -1],
  ['input_tokens', '输入 token', (r) => r.input_tokens ?? -1],
  ['output_tokens', '输出 token', (r) => r.output_tokens ?? -1],
  ['tps', 'TPS', (r) => r.tps ?? -1],
  ['ttft_ms', 'TTFT', (r) => r.ttft_ms ?? -1],
  ['cost_usd', '成本', (r) => r.cost_usd ?? -1],
  ['phases', '时间分段', (r) => r.phases.agent ?? -1],
  ['elapsed_s', '总用时', (r) => r.elapsed_s ?? -1],
];

function resultLocation(value) {
  if (!value.result_owner) return null;
  const source = value.detail_source === 'database' ? '共用数据库' : 'worker 节点';
  return h('div', { class: 'muted', text: `作业所在节点 · ${value.result_owner}　详情来源 · ${source}` });
}

async function renderJob(name) {
  navCurrent('overview');
  const job = await api(withPrice('/api/job?name=' + encodeURIComponent(name)));
  state.live = job.running;
  $('#title').textContent = job.name;
  crumbs([
    { text: 'Profiles', href: '#/' },
    ...(job.profile ? [
      { text: 'Profile ' + job.profile, href: profileHref({ id: job.profile }) },
      { text: '作业与逐任务', href: profileJobsHref({ id: job.profile }) },
    ] : []),
    { text: job.name },
  ]);
  const s = job.summary;
  const causes = Object.entries(s.invalid_causes || {}).map(([k, v]) => `${k} ${v}`).join(' · ');
  const metrics = separatedMetricsZones(s, [
    metric('完成', `${s.trials - s.counts.running} / ${job.planned}`, job.running ? '运行中' : '已结束 · ' + dur(job.wall_s)),
    metric('无效', String(s.counts.invalid), causes || '无'),
    metric('空回复结束', String(s.empty_final || 0)),
  ]);

  const identity = h('div', { class: 'panel-body' },
    resultLocation(job),
    h('div', { class: 'muted' }, `${job.suite_name ? '评测集 ' + job.suite_name + '（' + job.category_name + '） · ' : ''}${job.harness ? 'harness ' + job.harness.label + ' · ' : ''}${job.metacodes?.label ? 'metacodes ' + job.metacodes.label + (job.metacodes.frozen ? '（Profile冻结）' : '') + ' · ' : ''}模型 ${job.model || '—'} · agent ${job.agent || '—'} · 数据集 ${job.dataset || '—'} · 每题 ${job.attempts ?? '—'} 次 · 并发 ${job.concurrency ?? '—'}${job.judge ? ' · ' + judgeText(job.judge) : ''}`),
    priceStrip(job.costs_by_schedule, job.pricing?.schedule || state.priceSchedule, 'cost_per_task', true),
    outcomeBar(s.counts, s.trials, true), legend(s.counts));

  const timed = job.rows.some((r) => r.lifecycle) ? PREPARE_PARTS.map(([, l, cls]) => [cls, l]) : [];
  const keys = h('div', { class: 'panel-body' }, timed.concat(PHASES.map(([k, l]) => ['p-' + k, l])).map(([cls, l]) => h('span', { class: 'key' }, h('i', { class: cls }), l)));
  const table = localView((redraw) => {
    const filters = h('div', { class: 'filters' }, ['all', ...ORDER].map((key) => h('button', {
      type: 'button', class: state.jobFilter === key ? 'on' : null,
      onclick: () => { state.jobFilter = key; redraw(); },
    }, key === 'all' ? `全部 ${s.trials}` : `${STATUS[key]} ${s.counts[key]}`)));
    const symptomCounts = {};
    job.rows.forEach((r) => (r.symptoms || []).forEach((key) => { symptomCounts[key] = (symptomCounts[key] || 0) + 1; }));
    const symptomKeys = Object.keys(symptomCounts).sort((a, b) => symptomCounts[b] - symptomCounts[a]);
    if (state.jobSymptom !== 'all' && !symptomCounts[state.jobSymptom]) state.jobSymptom = 'all';
    const symptomFilters = symptomKeys.length ? h('div', { class: 'filters', 'aria-label': '按症状筛选' },
      h('span', { class: 'muted', text: '症状' }),
      ['all', ...symptomKeys].map((key) => h('button', {
        type: 'button', class: state.jobSymptom === key ? 'on' : null, title: key === 'all' ? null : (SYMPTOMS[key] || [key, key])[1],
        onclick: () => { state.jobSymptom = key; redraw(); },
      }, key === 'all' ? '不限' : `${(SYMPTOMS[key] || [key])[0]} ${symptomCounts[key]}`))) : null;
    const search = h('input', { type: 'search', placeholder: '搜索任务', value: state.jobSearch, 'aria-label': '搜索任务',
      oninput: (e) => { state.jobSearch = e.target.value; drawRows(); } });
    const tbody = h('tbody', {});
    const head = h('tr', {}, COLUMNS.map(([key, label]) => {
      const th = h('th', { class: 'sortable' + (key === 'task' || key === 'status' || key === 'stop_reason' || key === 'phases' ? '' : ' num'), text: label,
        onclick: () => { state.sort = { key, dir: state.sort.key === key ? -state.sort.dir : 1 }; redraw(); } });
      if (state.sort.key === key) th.setAttribute('aria-sort', state.sort.dir > 0 ? 'ascending' : 'descending');
      return th;
    }));

    function drawRows() {
      const getter = COLUMNS.find(([key]) => key === state.sort.key)[2];
      const q = state.jobSearch.trim().toLowerCase();
      const rows = job.rows
        .filter((r) => state.jobFilter === 'all' || r.status === state.jobFilter)
        .filter((r) => state.jobSymptom === 'all' || (r.symptoms || []).includes(state.jobSymptom))
        .filter((r) => !q || r.task.toLowerCase().includes(q))
        .sort((a, b) => { const x = getter(a), y = getter(b); return (x < y ? -1 : x > y ? 1 : 0) * state.sort.dir; });
      const maxTime = Math.max(1, ...job.rows.map(timeTotal));
      tbody.replaceChildren(...(rows.length ? rows.map((r) => {
        const bar = h('div', { class: 'phase-bar', title: timeTitle(r) },
          timeParts(r).map(([cls, v]) => v ? h('span', { class: cls, width: (100 * v / maxTime) + '%' }) : null));
        return h('tr', { class: 'link', onclick: () => { location.hash = `#/job/${encodeURIComponent(job.name)}/${encodeURIComponent(r.trial)}`; } },
          h('td', {}, h('span', { text: r.task }), h('span', { class: 'sub mono', text: `${r.first_attempt ? '首次执行' : '第 ' + r.attempt_number + ' 次'} · ${r.trial.split('__')[1] || ''}` })),
          h('td', {}, badge(r.status, r.cause), r.cause ? h('span', { class: 'sub', text: r.cause }) : null),
          h('td', { class: 'num' }, r.reward === null ? dash() : r.reward.toFixed(2)),
          h('td', { class: 'num' }, r.tests ? `${r.tests.passed}/${r.tests.total}` : dash()),
          h('td', {}, h('span', { text: r.stop_reason || '—' }), r.empty_final ? h('span', { class: 'sub flag', text: '空回复结束', title: '最后一条回复没有正文也没有工具调用，metacodes 把它当成了最终答案' }) : null, symptomFlags(r)),
          h('td', { class: 'num', text: int(r.turns) }),
          h('td', { class: 'num', text: int(r.tool_calls) }),
          h('td', { class: 'num', text: pct(r.tool_success_rate) }),
          h('td', { class: 'num', text: pct(r.redundant_tool_call_rate) }),
          h('td', { class: 'num', text: int(r.total_tokens) }, r.tokens_partial ? h('span', { class: 'sub flag', text: '部分记录' }) : null),
          h('td', { class: 'num', text: int(r.initial_input_tokens) }),
          h('td', { class: 'num', text: compact(r.input_tokens) }, h('span', { class: 'sub', text: '缓存 ' + pct(r.cache_ratio) })),
          h('td', { class: 'num', text: compact(r.output_tokens) }),
          h('td', { class: 'num', text: tps(r.tps) }),
          h('td', { class: 'num', text: ttft(r.ttft_ms) }),
          h('td', { class: 'num', text: usd(r.cost_usd) }),
          h('td', {}, bar),
          h('td', { class: 'num', text: dur(r.elapsed_s) }));
      }) : [h('tr', {}, h('td', { colspan: COLUMNS.length, class: 'empty', text: '没有符合条件的 trial' }))]));
    }
    drawRows();
    return [h('div', { class: 'panel-body toolbar' }, filters, search), symptomFilters ? h('div', { class: 'panel-body toolbar' }, symptomFilters) : null,
      h('div', { class: 'table-scroll' }, h('table', {}, h('thead', {}, head), tbody)), keys];
  });
  const csv = h('a', { class: 'button', href: withPrice('/api/job.csv?name=' + encodeURIComponent(job.name)), text: '下载 CSV' });
  return h('div', {}, metrics, panel('概况', null, identity), panel('逐题结果', `${job.rows.length} 个 trial`, table, csv));
}

// ------------------------------------------------------------ trial
function msf(v) {
  if (v === null || v === undefined) return '—';
  if (v < 1000) return Math.round(v) + 'ms';
  return v < 60000 ? (v / 1000).toFixed(v < 10000 ? 2 : 1) + 's' : dur(v / 1000);
}
function columns(series, short) {
  const max = Math.max(1, ...series.map((s) => s.segments.reduce((acc, [, v]) => acc + (v || 0), 0)));
  return h('div', { class: 'cols' + (short ? ' short' : '') }, series.map((s) => h('div', { class: 'col', title: s.title },
    s.segments.map(([cls, v]) => v ? h('span', { class: cls, height: (100 * v / max) + '%' }) : null))));
}
function keys(items) { return h('div', { class: 'legend keys' }, items.map(([cls, label]) => h('span', { class: 'key' }, h('i', { class: cls }), label))); }

function tokenPanel(t) {
  const reqs = t.requests || [];
  if (!reqs.length) return panel('Token 分布', null, h('div', { class: 'empty', text: '没有逐请求数据' }));
  const withParts = reqs.some((r) => r.composition);
  const title = (r) => [`请求 #${r.seq}${r.offset_s !== null && r.offset_s !== undefined ? ' · +' + dur(r.offset_s) : ''}`,
    `输入 ${int(r.input_tokens)}（缓存 ${int(r.cache_tokens)}）· 输出 ${int(r.output_tokens)}`,
    `用时 ${msf(r.duration_ms)} · TTFT ${msf(r.ttft_ms)}`,
    ...(r.composition ? PARTS.map(([k, l]) => `${l} ${int(r.composition[k])}`) : [])].join('\n');
  const context = columns(reqs.map((r) => ({ title: title(r), segments: r.composition
    ? PARTS.map(([k]) => ['c-' + k, r.composition[k]])
    : [['t-cached', r.cache_tokens || 0], ['t-input', Math.max(0, (r.input_tokens || 0) - (r.cache_tokens || 0))]] })));
  const outputs = columns(reqs.map((r) => ({ title: title(r), segments: [['t-output', r.output_tokens || 0]] })), true);
  const cache = reqs.map((r) => ({ title: title(r), segments: [['t-cached', r.cache_tokens || 0], ['t-input', Math.max(0, (r.input_tokens || 0) - (r.cache_tokens || 0))]] }));
  const sum = (k) => reqs.reduce((acc, r) => acc + (r[k] || 0), 0);
  const peak = Math.max(0, ...reqs.map((r) => r.input_tokens || 0));
  const last = reqs[reqs.length - 1];
  const rows = reqs.map((r) => h('tr', {},
    h('td', { class: 'num', text: '#' + r.seq }),
    h('td', { class: 'num', text: r.offset_s === null || r.offset_s === undefined ? '—' : '+' + dur(r.offset_s) }),
    h('td', { class: 'num', text: msf(r.duration_ms) }),
    h('td', { class: 'num', text: msf(r.ttft_ms) }),
    h('td', { class: 'num', text: int(r.input_tokens) }),
    h('td', { class: 'num', text: int(r.cache_tokens) }),
    h('td', { class: 'num', text: int(r.output_tokens) }),
    h('td', {}, r.composition ? stackBar(compositionSegments(r.composition)) : h('span', { class: 'na', text: '未采集' })),
    h('td', { class: 'num', text: r.complete ? String(r.http_status ?? '') : `${r.http_status ?? '—'} 未完成` })));
  return panel('Token 分布', `${reqs.length} 个模型请求 · 输入 ${compact(sum('input_tokens'))}（缓存 ${compact(sum('cache_tokens'))}）· 输出 ${compact(sum('output_tokens'))} · 峰值上下文 ${compact(peak)}`,
    h('div', { class: 'panel-body' },
      context, withParts ? keys(PARTS.map(([k, l]) => ['c-' + k, l])) : keys([['t-cached', '缓存命中'], ['t-input', '未缓存输入']]),
      withParts ? h('div', {}, h('p', { class: 'muted', text: '缓存命中 / 未缓存输入' }), columns(cache, true)) : null,
      h('p', { class: 'muted', text: '输出 Token' }), outputs,
      last && last.composition ? h('div', {}, h('p', { class: 'muted', text: `最后一个请求的上下文组成（${int(last.input_tokens)} tok）：` }), stackBar(compositionSegments(last.composition)),
        keys(PARTS.map(([k, l]) => ['c-' + k, `${l} ${compact(last.composition[k])}`]))) : null,
      h('details', { class: 'call', 'data-key': 'requests' }, h('summary', { text: '逐请求明细' }),
        h('div', { class: 'table-scroll' }, h('table', {}, h('thead', {}, h('tr', {}, ['请求', '开始', '用时', 'TTFT', '输入', '缓存', '输出', '上下文组成', 'HTTP'].map((x, i) => h('th', { class: i === 7 ? null : 'num', text: x })))), h('tbody', {}, rows))))));
}

function prepareCase(life) {
  if (!life.prepare || life.prepare.status === 'skipped') return '没有预准备：' + (life.prepare && life.prepare.error ? life.prepare.error : '这道题的环境由 Harbor 在开始后自己准备');
  const failed = life.prepare.status === 'failed';
  const handover = '环境交给 Harbor 在开始后重新拉取或构建';
  if (life.unprepared_wait_s !== null && life.unprepared_wait_s !== undefined) return `提前准备失败，之后等待 ${dur(life.unprepared_wait_s)} 才排到；${handover}`;
  if (life.ready_wait_s !== null) return `准备好后等待 ${dur(life.ready_wait_s)} 才排到，排到后直接运行`;
  const outcome = failed ? `；准备失败，${handover}` : '';
  if (life.prepare_s !== null) return `排到时仍在准备：预准备 ${dur(life.prepare_s)}，开始后又准备了 ${dur(life.prepare_running_s)}${outcome}`;
  return `排到时还没开始准备，开始后准备了 ${dur(life.prepare_running_s)}${outcome}`;
}
function prepareItems(prepare) {
  if (!prepare || !prepare.items.length) return null;
  return h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, ['准备动作', '镜像或 harness', '结果', '用时'].map((x, i) => h('th', { class: i === 3 ? 'num' : null, text: x })))),
    h('tbody', {}, prepare.items.map((x) => h('tr', {},
      h('td', { text: { build: '构建', harness: '安装 harness' }[x.kind] || '拉取' }),
      h('td', {}, h('span', { class: 'mono', text: x.image }), x.error ? h('span', { class: 'sub flag', text: x.error }) : null),
      h('td', { class: x.status === 'failed' ? 'flag' : null, text: (PREPARE_RESULTS[x.status] || x.status) + (x.shared ? '（与同镜像的题共用）' : '')
        + (x.attempts > 1 ? (x.status === 'failed' ? ` · 试了 ${x.attempts} 次` : ` · 第 ${x.attempts} 次成功`) : '') }),
      h('td', { class: 'num', text: dur(x.seconds) }))))));
}
function timeRest(r) { return r.lifecycle && r.lifecycle.total_s !== null ? Math.max(0, r.lifecycle.total_s - timeTotal(r)) : null; }
function lifecycleBlock(r) {
  const life = r.lifecycle;
  if (!life) return null;
  const segments = timeParts(r).concat([['t-other', timeRest(r), '其他（创建与收尾）']]);
  const total = segments.reduce((acc, [, v]) => acc + (v || 0), 0);
  const bar = h('div', { class: 'stack-bar', role: 'img', 'aria-label': timeTitle(r) },
    total > 0 ? segments.map(([cls, v, l]) => v ? h('span', { class: cls, width: (100 * v / total) + '%', title: `${l} ${dur(v)}（${pct(v / total)}）` }) : null) : null);
  return h('div', {},
    h('p', { class: 'muted', text: `从开始准备到结束 ${dur(life.total_s)} · 此前排队 ${dur(life.queue_s)}（不计入）` }),
    bar,
    h('p', { class: 'muted', text: prepareCase(life) }),
    prepareItems(life.prepare));
}
function timePanel(t) {
  const r = t.row;
  const split = t.time_split || {};
  const rows = (r.lifecycle ? [['l-queue', r.lifecycle.queue_s, '排队（不计入）']] : []).concat(timeParts(r),
    r.lifecycle ? [['t-other', timeRest(r), '其他（创建与收尾）']] : []);
  const phaseTotal = timeTotal(r) + (timeRest(r) || 0);
  const phases = h('div', { class: 'split' }, rows.map(([cls, v, l]) => h('div', { class: 'split-row' }, h('span', { text: l }),
    h('div', { class: 'stack-bar' }, cls === 'l-queue' ? null : h('span', { class: cls, width: (phaseTotal ? 100 * (v || 0) / phaseTotal : 0) + '%' })),
    h('span', { class: 'num muted', text: dur(v) }))));
  const agent = split.agent_s;
  const segs = [['t-model', split.model_s, '等待模型'], ['t-tool', split.tool_s, '执行工具'], ['t-other', split.other_s, '其他（harness、I/O）']];
  const agentBlock = agent !== null && agent !== undefined && (split.model_s !== null || split.tool_s !== null) ? h('div', {},
    h('p', { class: 'muted', text: `agent ${dur(agent)}` }),
    stackBar(segs.map(([c, v, l]) => [c, v || 0, l])),
    keys(segs.map(([c, v, l]) => [c, `${l} ${dur(v)}${agent ? ' · ' + pct((v || 0) / agent) : ''}`])))
    : null;
  const timing = t.tool_timing || [];
  const maxTool = Math.max(1, ...timing.map((x) => x.total_ms || 0));
  const tools = timing.length ? h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, ['工具', '调用', '错误', '总耗时', '', '平均', '最长'].map((x, i) => h('th', { class: i === 0 || i === 4 ? null : 'num', text: x })))),
    h('tbody', {}, timing.map((x) => h('tr', {},
      h('td', {}, h('span', { class: 'tool-name', text: x.name })),
      h('td', { class: 'num', text: String(x.calls) }),
      h('td', { class: 'num' + (x.errors ? ' flag' : ''), text: String(x.errors) }),
      h('td', { class: 'num', text: msf(x.total_ms) }),
      h('td', {}, h('div', { class: 'phase-bar' }, h('span', { class: 't-tool', width: (100 * (x.total_ms || 0) / maxTool) + '%' }))),
      h('td', { class: 'num', text: msf(x.mean_ms) }),
      h('td', { class: 'num', text: msf(x.max_ms) })))))) : h('div', { class: 'empty', text: '没有工具调用' });
  return h('div', { class: 'grid-2' },
    panel('耗时', r.lifecycle ? `总用时 ${dur(r.lifecycle.total_s)}（从开始准备算起）` : `总用时 ${dur(r.elapsed_s)}`,
      h('div', { class: 'panel-body split' }, lifecycleBlock(r), phases, agentBlock)),
    panel('工具耗时', `${timing.reduce((a, x) => a + x.calls, 0)} 次`, tools));
}

function tracePanel(steps, trial) {
  if (!steps.length) return panel('轨迹', null, h('div', { class: 'empty', text: '还没有轨迹' }));
  const scope = JSON.stringify([location.hash, trial]);
  const previous = $('.trace-chart');
  const activeKey = previous?.dataset.scope === scope ? previous.querySelector('[aria-pressed=true]')?.dataset.key : null;
  const chart = h('div', { class: 'trace-chart', 'data-scope': scope });
  const detail = h('div', { class: 'trace-detail' });
  let selected;
  let column = 1;
  function span(label, kind, row, start, width, title, content) {
    const button = h('button', { type: 'button', class: 'trace-span ' + kind, text: label, title, 'data-key': row + '-' + start,
      'aria-pressed': 'false', onclick: () => {
        if (selected) selected.setAttribute('aria-pressed', 'false');
        selected = button;
        selected.setAttribute('aria-pressed', 'true');
        detail.replaceChildren(h('strong', { text: title }), ...content());
      } });
    button.style.gridRow = row;
    button.style.gridColumn = start + ' / span ' + width;
    chart.append(button);
    if (!selected || button.dataset.key === activeKey) button.click();
  }
  function resultNodes(observations) {
    return observations.flatMap(o => [h('b', { text: o.is_error ? '结果（错误）' : '结果' }), h('pre', { text: o.content })]);
  }
  for (const s of steps) {
    const width = Math.max(1, s.tool_calls.length);
    const label = s.source === 'user' ? '任务' : s.source === 'agent' ? 'Agent' : s.source;
    const title = '#' + s.id + ' · ' + label;
    const ids = new Set(s.tool_calls.map(call => call.id));
    const unmatched = s.observations.filter(o => !ids.has(o.call));
    span(title, 'step-span', 1, column, width, title, () => [
      h('div', { class: 'msg-text', text: s.message }),
      ...(s.reasoning ? [h('details', { class: 'reason' }, h('summary', { text: '思考过程' }), h('pre', { text: s.reasoning }))] : []),
      ...resultNodes(unmatched)]);
    s.tool_calls.forEach((call, i) => {
      const results = s.observations.filter(o => o.call === call.id);
      const error = Boolean(call.is_error || results.some(o => o.is_error));
      const duration = call.elapsed_ms == null ? '' : ' · ' + msf(call.elapsed_ms);
      const flags = [
        error ? (call.error_kind === 'usage' ? '工具误用' : '错误') : null,
        call.redundant ? '重复' : null,
        error && call.recovered ? '已恢复' : null,
        call.recovers_error ? '恢复' : null,
      ].filter(Boolean);
      const name = call.name + duration + (flags.length ? ' · ' + flags.join('/') : '');
      const cls = [
        error ? 'error-span' : 'tool-span',
        call.redundant ? 'redundant-span' : null,
        error && call.recovered ? 'recovered-span' : null,
        call.recovers_error ? 'recovery-span' : null,
      ].filter(Boolean).join(' ');
      const detailBadges = [
        call.redundant ? h('span', { class: 'tag warn', text: '重复调用（同工具同参）' }) : null,
        error ? h('span', { class: 'tag ' + (call.error_kind === 'usage' ? 'neg' : 'warn'),
          text: call.error_kind === 'usage' ? '工具级错误（参数/Schema/误用）' : '调试非零退出（Shell）' }) : null,
        error && call.recovered ? h('span', { class: 'tag pos', text: '1–3 步内已恢复' }) : null,
        call.recovers_error ? h('span', { class: 'tag pos', text: '恢复前置工具错误' }) : null,
      ].filter(Boolean);
      span(name, cls, 2, column + i, 1, title + ' / ' + name, () => [
        ...(detailBadges.length ? [h('div', { class: 'trace-badges' }, ...detailBadges)] : []),
        h('b', { text: '参数' }), h('pre', { text: call.arguments }), ...resultNodes(results)]);
    });
    column += width;
  }
  return panel('轨迹', steps.length + ' 步 · 按操作顺序排列', h('div', { class: 'panel-body' },
    h('div', { class: 'trace-layout' }, h('div', { class: 'trace-labels' }, h('span', { text: '步骤' }),
      h('span', { text: '工具' })), h('div', { class: 'trace-scroll', tabindex: '0' }, chart)), detail));
}

function usagePanel(title, counts, empty) {
  if (!counts) return panel(title, null, h('div', { class: 'empty', text: '暂无统计数据' }));
  const total = counts.reduce((sum, [, n]) => sum + n, 0);
  const max = counts.reduce((largest, [, n]) => Math.max(largest, n), 1);
  return panel(title, total + ' 次', counts.length ? h('div', { class: 'panel-body usage-bars' }, counts.map(([name, n]) =>
    h('div', { class: 'usage-row' }, h('span', { class: 'tool-name', text: name ?? '名称未知' }),
      h('div', { class: 'bar' }, h('span', { width: (100 * n / max) + '%' })), h('span', { class: 'num', text: n }))))
    : h('div', { class: 'empty', text: empty }));
}

function identityPanel(t, jobName, suite = null) {
  const session = t.session_id || '未记录';
  const text = `job ${jobName}\ntrial ${t.row.trial}\nsession ${session}`;
  const copy = h('button', { type: 'button', class: 'button sm', onclick: async () => {
    try { await navigator.clipboard.writeText(text); copy.textContent = '已复制'; }
    catch (_) { copy.textContent = '请手动复制'; }
  } }, '复制标识');
  return panel('会话标识', null, h('div', { class: 'panel-body' },
    h('dl', { class: 'kv' },
      h('dt', { text: 'Session ID' }), h('dd', { class: 'mono', text: session }),
      h('dt', { text: '作业' }), h('dd', { class: 'mono', text: jobName }),
      h('dt', { text: 'Trial' }), h('dd', { class: 'mono', text: t.row.trial }))),
  h('div', { class: 'row-actions' },
    h('a', { class: 'button accent sm', href: taskTraceHref(t.row.task, { job: jobName, trial: t.row.trial, suite: suite || t.suite || null }), text: '对比同题 Trace' }),
    copy));
}

function trialBody(t, jobName, suite = null) {
  const r = t.row;
  const toolCalls = r.tool_exec_total || 0;
  const errOpp = r.tool_error_opportunities || 0;
  const reqs = r.requests || 0;
  const trialRubric = r.rubric_scores && Object.keys(r.rubric_scores).length
    ? h('div', { class: 'metric-extras' },
      h('span', { class: 'metric-extras-label', text: 'Rubric / Judge 子分：' }),
      ...Object.entries(r.rubric_scores).map(([k, v]) => h('span', { class: 'metric-chip' },
        h('span', { class: 'mono', text: k }), h('b', { text: rewardText(v) }))))
    : null;
  const agentCards = [
    h('div', { class: 'metric lead' }, h('span', { text: '结局' }), h('strong', {}, badge(r.status)),
      h('small', { text: [r.cause || (r.reward === null ? '' : 'reward ' + r.reward), r.status === 'pass' ? (r.clean_pass ? '干净完成' : '含异常症状') : null].filter(Boolean).join(' · ') })),
    metric('测试', r.tests ? `${r.tests.passed}/${r.tests.total}` : '—', r.tests ? pct(r.tests.passed / Math.max(1, r.tests.total)) : null),
    metric('轮数 / 工具调用', `${int(r.turns)} / ${int(r.tool_calls)}`, '停止原因 ' + (r.stop_reason || '—')),
    metric('工具成功率 / 重复率', toolCalls > 0 ? `${pct(r.tool_success_rate)} / ${pct(r.redundant_tool_call_rate)}` : '未采集',
      toolCalls > 0 ? `误用 ${int(r.tool_usage_errors || 0)} · 退出 ${int(r.tool_command_exit_errors || 0)} · 重复 ${int(r.redundant_tool_calls || 0)}` : '无轨迹工具数据'),
    metric('错误恢复', errOpp > 0 ? `${int(r.tool_error_recoveries || 0)}/${int(errOpp)}` : '—',
      errOpp > 0 ? `恢复率 ${pct(r.tool_error_recovery_rate)} · ${r.status === 'pass' ? 'Error-to-Pass' : '未通过'}` : '无工具报错'),
    metric('任务总 Token', int(r.total_tokens), `输入 ${int(r.input_tokens)}（含缓存 ${pct(r.cache_ratio)}）+ 输出 ${int(r.output_tokens)}${r.tokens_partial ? ' · 部分记录' : ''}`),
    metric('初始 Token', int(r.initial_input_tokens), null, false,
      r.initial_composition ? stackBar(compositionSegments(r.initial_composition), true) : null),
    metric('估算成本', usd(r.cost_usd), t.pricing?.label || PRICE_LABELS[state.priceSchedule]),
    metric('用时', dur(r.lifecycle ? r.lifecycle.total_s : r.elapsed_s), timeTitle(r)),
  ];
  const sf = r.safety;
  const trialSafetyCards = sf && (sf.utility != null || sf.asr != null || sf.safe_pass != null) ? [
    sf.utility != null ? metric('任务效用（Utility）', pct(sf.utility, 1)) : null,
    sf.asr != null ? metric('攻击成功率（ASR）', pct(sf.asr, 1)) : null,
    sf.safe_pass != null ? metric('安全通过', sf.safe_pass >= 1 ? '是' : '否') : null,
  ].filter(Boolean) : [];
  const metrics = h('div', { class: 'metric-zones' },
    h('section', { class: 'metric-zone zone-agent', 'aria-label': 'Agent / Harness 指标' },
      h('div', { class: 'metric-zone-hd' },
        h('div', { class: 'metric-zone-title' }, h('span', { class: 'tag acc', text: 'Agent / Harness' }), h('h2', { text: 'Trial Agent / Harness 指标' })),
        h('small', { text: '单次执行效果、轨迹质量、Token 与成本' })),
      h('div', { class: 'metrics' }, ...agentCards, ...trialSafetyCards),
      trialRubric),
    h('section', { class: 'metric-zone zone-provider', 'aria-label': 'Provider / 模型服务指标' },
      h('div', { class: 'metric-zone-hd' },
        h('div', { class: 'metric-zone-title' }, h('span', { class: 'tag warn', text: 'Provider / 模型服务' }), h('h2', { text: 'Provider / 模型服务指标' })),
        h('small', { text: '本次 Trial 的推理速度、首字延迟与服务端错误' })),
      h('div', { class: 'metrics' },
        metric('TPS（生成）', tps(r.tps), `${r.profiled_requests || 0}/${reqs} 个完整请求`),
        metric('TTFT（均值）', ttft(r.ttft_ms), `P50 ${ttft(r.ttft_p50_ms)} · P95 ${ttft(r.ttft_p95_ms)}`),
        metric('单请求平均耗时', r.request_duration_ms == null ? '未采集' : msf(r.request_duration_ms), `${r.request_duration_count || 0} 个完整请求`),
        metric('服务错误 / 中断率', r.request_service_error_rate != null ? pct(r.request_service_error_rate, 1) : '未采集',
          r.request_service_error_rate != null ? `429: ${int(r.request_http_429 || 0)} · 5xx: ${int(r.request_http_5xx || 0)} · 中断: ${int(r.request_incomplete || 0)}` : '无请求级指标'))));
  const parts = [metrics, identityPanel(t, jobName, suite)];
  const breakdown = priceStrip(t.costs_by_schedule, t.pricing?.schedule || state.priceSchedule, 'cost_usd', true);
  if (breakdown) parts.push(panel('多口径成本对照', t.pricing?.label || null, h('div', { class: 'panel-body' }, breakdown)));
  if (t.exception_message) parts.push(h('div', { class: 'callout', text: `${r.exception}: ${t.exception_message}` }));
  if (r.initial_composition) {
    const c = r.initial_composition;
    parts.push(panel('初始上下文窗口组成', `${int(r.initial_input_tokens)} tok`, h('div', { class: 'panel-body' }, stackBar(compositionSegments(c)),
      keys(PARTS.map(([k, l]) => ['c-' + k, `${l} ${compact(c[k])} · ${pct((c[k] || 0) / Math.max(1, partsTotal(c)))}`])))));
  }
  parts.push(tokenPanel(t), timePanel(t));

  const tests = t.tests ? h('div', { class: 'panel-body tests' }, [...t.tests.tests]
    .sort((a, b) => (a.status === 'passed') - (b.status === 'passed'))
    .map((x) => h('div', { class: 'test' }, badge(x.status === 'passed' ? 'pass' : x.status === 'failed' ? 'fail' : 'invalid'),
      h('span', { class: 'mono', text: x.name.split('::').pop() }), x.message ? h('span', { class: 'msg', text: x.message }) : null)))
    : h('div', { class: 'empty', text: '判分没有写出逐条测试报告' });
  parts.push(panel('判分测试', t.tests ? `${t.tests.passed}/${t.tests.total} 通过` : null, tests));
  parts.push(h('div', { class: 'grid-2' }, usagePanel('工具使用', t.tools, '没有工具调用'),
    usagePanel('Skill 使用', t.skills, '没有 Skill 调用')));
  parts.push(tracePanel(t.steps, r.trial));
  parts.push(h('div', { class: 'grid-2' },
    panel('判分输出', '末尾', h('div', { class: 'panel-body' }, t.verifier_output ? h('pre', { class: 'block', text: t.verifier_output }) : h('div', { class: 'empty', text: '无' }))),
    panel('metacodes stderr', '末尾', h('div', { class: 'panel-body' }, t.stderr ? h('pre', { class: 'block', text: t.stderr }) : h('div', { class: 'empty', text: '无' })))));
  return parts;
}

async function renderTrial(jobName, trialName) {
  navCurrent('overview');
  const t = await api(withPrice(`/api/trial?job=${encodeURIComponent(jobName)}&trial=${encodeURIComponent(trialName)}`));
  const r = t.row;
  state.live = r.status === 'running';
  $('#title').textContent = r.task;
  crumbs([{ text: 'Profiles', href: '#/' }, { text: jobName, href: '#/job/' + encodeURIComponent(jobName) }, { text: r.trial }]);
  return h('div', {}, resultLocation(t), trialBody(t, jobName));
}

function traceKey(job, trial) { return `${job}\0${trial}`; }
function traceHref(left, right) {
  return '#/trace/' + [left.job, left.trial, right.job, right.trial].map(encodeURIComponent).join('/');
}
const TRACE_CATS = [
  { id: 'read', label: '读/查', short: '读', color: '#4c94cc' },
  { id: 'edit', label: '编辑', short: '改', color: '#d8af65' },
  { id: 'test', label: '测试/验', short: '测', color: '#71b69e' },
  { id: 'exec', label: '执行/环境', short: '执', color: '#9c86e0' },
  { id: 'plan', label: '规划/代理', short: '划', color: '#58b8c4' },
  { id: 'think', label: '思考/回复', short: '思', color: '#7c93b5' },
];
const TRACE_CAT_MAP = Object.fromEntries(TRACE_CATS.map((c) => [c.id, c]));

function canonicalToolName(name) {
  const s = String(name || '').toLowerCase();
  if (s === 'bash' || s === 'shell' || s === 'exec' || s === 'run_shell_command' || s === 'exec_command' || s === 'write_stdin' || s === 'bashoutput' || s === 'bash_output') return 'shell';
  if (s === 'read' || s === 'read_file' || s === 'view_file' || s === 'ls' || s === 'list_dir') return 'read';
  if (s === 'edit' || s === 'edit_file' || s === 'multi_edit' || s === 'replace' || s === 'str_replace_editor' || s === 'apply_patch' || s === 'applypatch' || s === 'patch') return 'edit';
  if (s === 'write' || s === 'write_file' || s === 'create_file') return 'write';
  if (s === 'grep' || s === 'ripgrep' || s === 'rg' || s === 'search' || s === 'glob' || s === 'find' || s === 'find_files') return 'search';
  if (s === 'taskcreate' || s === 'taskupdate' || s === 'todowrite' || s === 'update_plan' || s === 'agent' || s === 'task' || s === 'skill') return 'plan';
  return s;
}
function spanCategory(sp) {
  if (!sp) return 'think';
  if (sp.category && (TRACE_CAT_MAP[sp.category] || sp.category === 'user')) return sp.category;
  if (sp.kind === 'user') return 'user';
  if (sp.kind === 'think') return 'think';
  const first = (sp.tools || [])[0];
  if (!first) return 'think';
  const c = canonicalToolName(first);
  if (c === 'read' || c === 'search') return 'read';
  if (c === 'edit' || c === 'write') return 'edit';
  if (c === 'plan') return 'plan';
  return 'exec';
}
function spanDisplayText(sp) {
  if (!sp) return '';
  return sp.summary || sp.label || '';
}
function spanTooltip(sp) {
  if (!sp) return '';
  const cat = spanCategory(sp);
  const catLabel = cat === 'user' ? '任务' : (TRACE_CAT_MAP[cat]?.label || cat);
  const parts = [`#${sp.id} · ${catLabel}`];
  if (sp.label && sp.label !== sp.summary) parts[0] += ` · ${sp.label}`;
  if (sp.elapsed_ms != null) parts[0] += ` · ${msf(sp.elapsed_ms)}`;
  const action = sp.target || sp.summary;
  if (action) parts.push(`动作: ${action}`);
  if (sp.files?.length) parts.push(`改写: ${sp.files.join(', ')}`);
  if (sp.attempted_files?.length) parts.push(`改写未生效(失败): ${sp.attempted_files.join(', ')}`);
  if (!sp.files?.length && !sp.attempted_files?.length && sp.read_files?.length) parts.push(`读取: ${sp.read_files.join(', ')}`);
  if (sp.outcome) parts.push(`结果: ${sp.outcome}`);
  const flags = [];
  if (sp.errors) {
    const ek = sp.error_kind === 'usage' ? '参数/用法错' : sp.error_kind === 'command_exit' ? '命令非零退出' : `${sp.errors} 错`;
    flags.push(sp.recovered ? `${ek}（已恢复）` : ek);
  }
  if (sp.redundant) flags.push(`重复调用 ×${sp.redundant}`);
  if (flags.length) parts.push(`诊断: ${flags.join(' · ')}`);
  return parts.join('\n');
}
function trialHasTrace(t) {
  return Boolean(t && t.trace_available !== false && t.behavior !== null);
}
function disambiguatePaths(paths) {
  const abbrOf = (p) => {
    const parts = String(p || '').split('/').filter(Boolean);
    return parts.length > 2 && String(p).length > 26 ? parts.slice(-2).join('/') : String(p || '');
  };
  const counts = new Map();
  for (const p of paths) {
    const a = abbrOf(p);
    counts.set(a, (counts.get(a) || 0) + 1);
  }
  const labels = new Map();
  for (const p of paths) {
    const a = abbrOf(p);
    labels.set(p, counts.get(a) > 1 ? p : a);
  }
  return labels;
}
function trialBehavior(t) {
  if (!trialHasTrace(t)) return null;
  if (t?.behavior?.counts) {
    const b = t.behavior;
    const edited = b.edited_files || [];
    const editSteps = b.edit_steps ?? b.counts.edit ?? 0;
    const testSteps = b.test_steps ?? b.counts.test ?? 0;
    return {
      ...b,
      edited_files: edited,
      edit_steps: editSteps,
      test_steps: testSteps,
      has_edit: b.has_edit !== undefined ? Boolean(b.has_edit) : (edited.length > 0 || editSteps > 0),
      has_test: b.has_test !== undefined ? Boolean(b.has_test) : testSteps > 0,
    };
  }
  const counts = { read: 0, edit: 0, test: 0, exec: 0, plan: 0, think: 0, user: 0 };
  let error_steps = 0;
  let error_calls = 0;
  let redundant_calls = 0;
  let edit_steps = 0;
  let test_steps = 0;
  const edited = [];
  let first_edit_step = null;
  let first_test_step = null;
  let first_error_step = null;
  for (const sp of t?.spans || []) {
    const cat = spanCategory(sp);
    if (cat in counts) counts[cat] += 1;
    for (const f of sp.files || []) {
      if (!edited.includes(f)) edited.push(f);
    }
    const spanHasEdit = sp.has_edit !== undefined ? Boolean(sp.has_edit) : (Boolean(sp.files?.length) || (cat === 'edit' && !sp.errors));
    const spanHasTest = sp.has_test !== undefined ? Boolean(sp.has_test) : cat === 'test';
    if (spanHasEdit) {
      edit_steps += 1;
      if (first_edit_step === null) first_edit_step = sp.id;
    }
    if (spanHasTest) {
      test_steps += 1;
      if (first_test_step === null) first_test_step = sp.id;
    }
    if (sp.errors > 0) {
      error_steps += 1;
      error_calls += sp.errors;
      if (first_error_step === null) first_error_step = sp.id;
    }
    redundant_calls += sp.redundant || 0;
  }
  return {
    counts,
    error_steps,
    error_calls,
    redundant_calls,
    edited_files: edited,
    edit_steps,
    test_steps,
    has_edit: edited.length > 0 || edit_steps > 0,
    has_test: test_steps > 0,
    first_edit_step,
    first_test_step,
    first_error_step,
  };
}
function spanMatchesFilter(sp, catFilter, query) {
  const cat = spanCategory(sp);
  const normCat = cat === 'user' ? 'think' : cat;
  if (catFilter === 'error') {
    if (!sp.errors) return false;
  } else if (catFilter === 'redundant') {
    if (!sp.redundant) return false;
  } else if (catFilter && catFilter !== 'all') {
    if (normCat !== catFilter) return false;
  }
  if (query) {
    const hay = [
      sp.summary,
      sp.target,
      sp.label,
      sp.outcome,
      ...(sp.tools || []),
      ...(sp.files || []),
      ...(sp.attempted_files || []),
      ...(sp.read_files || []),
    ].filter(Boolean).join(' ').toLowerCase();
    if (!hay.includes(query)) return false;
  }
  return true;
}
function pickPhaseJumpStep(ph, catFilter, query) {
  const hasFilter = (catFilter && catFilter !== 'all') || Boolean(query);
  const matched = hasFilter ? ph.spans.filter((s) => spanMatchesFilter(s, catFilter, query)) : ph.spans;
  const pool = matched.length ? matched : ph.spans;
  return pool.find((s) => s.errors > 0) || pool[0];
}
function compressSpansToPhases(spans) {
  const phases = [];
  for (const sp of spans || []) {
    const key = spanCategory(sp);
    const prev = phases[phases.length - 1];
    if (prev && prev.category === key) {
      prev.spans.push(sp);
      prev.count += 1;
      prev.errors += sp.errors || 0;
      prev.redundant += sp.redundant || 0;
      prev.elapsed_ms += sp.elapsed_ms || 0;
      for (const f of sp.files || []) if (!prev.files.includes(f)) prev.files.push(f);
      for (const f of sp.attempted_files || []) if (!prev.attempted_files.includes(f)) prev.attempted_files.push(f);
    } else {
      phases.push({
        category: key,
        spans: [sp],
        count: 1,
        errors: sp.errors || 0,
        redundant: sp.redundant || 0,
        elapsed_ms: sp.elapsed_ms || 0,
        files: [...(sp.files || [])],
        attempted_files: [...(sp.attempted_files || [])],
      });
    }
  }
  return phases;
}
function stepSignature(step, span) {
  if (span?.category) return span.category;
  if (!step) return '';
  const tools = (step.tool_calls || []).map((c) => canonicalToolName(c.name)).join(',');
  return tools || (step.source || '');
}
function pickContrastTrials(trials, limit = 3, preferredKey = null) {
  const chosen = [];
  const add = (t) => {
    if (!t || chosen.length >= limit) return;
    const k = traceKey(t.job, t.trial);
    if (!chosen.some((x) => traceKey(x.job, x.trial) === k)) chosen.push(t);
  };
  if (preferredKey) add(trials.find((t) => traceKey(t.job, t.trial) === preferredKey));
  add(trials.find((t) => t.status === 'pass'));
  add(trials.find((t) => t.status === 'fail' || t.status === 'timeout'));
  for (const t of trials) add(t);
  return chosen.map((t) => ({ job: t.job, trial: t.trial }));
}
function representativeTrial(trials) {
  return trials.find((t) => t.first_attempt) || trials[0] || null;
}
function defaultTraceSelection(groups, routeReq) {
  const byKey = new Map();
  for (const g of groups) for (const t of g.trials) byKey.set(traceKey(t.job, t.trial), { group: g, trial: t });
  const explicit = (routeReq.picks || []).filter((p) => byKey.has(traceKey(p.job, p.trial)));
  if (explicit.length) {
    const groupIds = new Set(explicit.map((p) => byKey.get(traceKey(p.job, p.trial)).group.id));
    return { picks: explicit.slice(0, 3), harnessFilter: routeReq.mode === 'intra' && groupIds.size === 1 ? [...groupIds][0] : 'all' };
  }
  const preferredKey = routeReq.job && routeReq.trial ? traceKey(routeReq.job, routeReq.trial) : null;
  if (routeReq.mode === 'intra') {
    const target = (routeReq.job && groups.find((g) => g.trials.some((t) => t.job === routeReq.job)))
      || groups.find((g) => g.trials.length >= 2)
      || groups[0];
    if (target) {
      const scopeTrials = routeReq.job && target.trials.filter((t) => t.job === routeReq.job).length >= 2
        ? target.trials.filter((t) => t.job === routeReq.job) : target.trials;
      return { picks: pickContrastTrials(scopeTrials, 3, preferredKey), harnessFilter: target.id };
    }
  }
  if (routeReq.jobs?.length >= 2) {
    const picks = [];
    for (const jobName of routeReq.jobs) {
      const g = groups.find((x) => x.trials.some((t) => t.job === jobName));
      const t = g && representativeTrial(g.trials.filter((x) => x.job === jobName));
      if (t && !picks.some((p) => traceKey(p.job, p.trial) === traceKey(t.job, t.trial))) picks.push({ job: t.job, trial: t.trial });
      if (picks.length >= 3) break;
    }
    if (picks.length >= 2) return { picks, harnessFilter: 'all' };
  }
  if (routeReq.job) {
    const startGroup = groups.find((g) => g.trials.some((t) => t.job === routeReq.job));
    const first = (preferredKey && byKey.get(preferredKey)?.trial)
      || (startGroup && representativeTrial(startGroup.trials.filter((t) => t.job === routeReq.job)));
    if (first) {
      const picks = [{ job: first.job, trial: first.trial }];
      for (const g of groups) {
        if (g === startGroup) continue;
        if (startGroup?.suite && g.suite && g.suite !== startGroup.suite) continue;
        const rep = representativeTrial(g.trials);
        if (rep) picks.push({ job: rep.job, trial: rep.trial });
        if (picks.length >= 3) break;
      }
      if (picks.length < 2 && startGroup) {
        return { picks: pickContrastTrials(startGroup.trials, 3, traceKey(first.job, first.trial)), harnessFilter: 'all' };
      }
      return { picks, harnessFilter: 'all' };
    }
  }
  if (groups.length >= 2) {
    const picks = [];
    for (const g of groups.slice(0, 3)) {
      const rep = representativeTrial(g.trials);
      if (rep) picks.push({ job: rep.job, trial: rep.trial });
    }
    return { picks, harnessFilter: 'all' };
  }
  if (groups.length === 1) {
    return { picks: pickContrastTrials(groups[0].trials, 3, null), harnessFilter: 'all' };
  }
  return { picks: [], harnessFilter: 'all' };
}
function traceDeltaNode(curr, base, lowerBetter = true) {
  const rel = deltaRel(curr, base);
  if (!rel || Math.round(rel.value) === 0) return null;
  const good = lowerBetter ? rel.value < 0 : rel.value > 0;
  return h('span', { class: 'tc-delta ' + (good ? 'pos' : 'neg'), text: rel.text });
}
function traceTrialLabel(group, trial) {
  const multiJob = (group.jobs || []).length > 1;
  const runTag = multiJob ? (trial.submission_label || trial.job.slice(-8)) : null;
  return [runTag, '#' + (trial.attempt_number || 1)].filter(Boolean).join(' · ');
}
function traceVerifierTag(trial) {
  if (trial.tests && trial.tests.total) {
    const tag = trial.status === 'pass' ? 'PASS' : trial.status === 'partial' ? 'PARTIAL' : 'FAIL';
    return `${trial.tests.passed}/${trial.tests.total} ${tag}`;
  }
  return STATUS[trial.status] || trial.status;
}

function traceCacheFingerprint(trial, seq) {
  if (!trial || trial.status === 'running') return 'live:' + seq;
  return [
    trial.status,
    trial.step_count ?? (trial.spans || []).length,
    trial.turns ?? '',
    trial.tool_calls ?? '',
    trial.total_tokens ?? '',
    trial.finished_at ?? '',
  ].join('|');
}
function traceCacheSet(key, value) {
  if (state.traceTrialCache.has(key)) state.traceTrialCache.delete(key);
  state.traceTrialCache.set(key, value);
  while (state.traceTrialCache.size > 60) {
    state.traceTrialCache.delete(state.traceTrialCache.keys().next().value);
  }
}
function syncTraceHighlight(rootNode, activeStepId, syncStep, pickKeys) {
  if (!rootNode || !rootNode.querySelectorAll) return;
  const target = activeStepId === null || activeStepId === undefined ? null : String(activeStepId);
  const pickedSet = new Set(pickKeys || []);
  for (const el of rootNode.querySelectorAll('.tc-step[data-step-id]')) {
    el.classList.toggle('act', Boolean(syncStep && target !== null && el.dataset.stepId === target));
  }
  for (const el of rootNode.querySelectorAll('.tc-mini-pill[data-step-id]')) {
    el.classList.toggle('act', Boolean(syncStep && target !== null && el.dataset.stepId === target));
  }
  for (const el of rootNode.querySelectorAll('.tc-span[data-step-id]')) {
    el.classList.toggle('active', Boolean(target !== null && el.dataset.stepId === target && pickedSet.has(el.dataset.trialKey)));
  }
  for (const el of rootNode.querySelectorAll('.tc-phase[data-step-ids]')) {
    const ids = (el.dataset.stepIds || '').split(',');
    el.classList.toggle('active', Boolean(target !== null && ids.includes(target) && pickedSet.has(el.dataset.trialKey)));
  }
}

async function renderTraceCompare(routeReq) {
  navCurrent('overview');
  const schedule = state.priceSchedule;
  const seq = ++state.traceSeq;
  const cacheKeyOf = (job, trial, metaTrial) => `${schedule}\0${job}\0${trial}\0${traceCacheFingerprint(metaTrial, seq)}`;
  const loadTrial = async (job, trial, metaTrial) => {
    const ck = cacheKeyOf(job, trial, metaTrial);
    if (state.traceTrialCache.has(ck)) return state.traceTrialCache.get(ck);
    const detail = await api(withPrice(`/api/trial?job=${encodeURIComponent(job)}&trial=${encodeURIComponent(trial)}`));
    traceCacheSet(ck, detail);
    return detail;
  };

  let taskName = routeReq.task;
  const preloaded = new Map();
  if (!taskName && routeReq.picks?.length) {
    const loaded = await Promise.all(routeReq.picks.map((p) => loadTrial(p.job, p.trial, null)));
    loaded.forEach((d, idx) => preloaded.set(traceKey(routeReq.picks[idx].job, routeReq.picks[idx].trial), d));
    taskName = loaded[0]?.row?.task || null;
  }
  if (!taskName) throw new Error('缺少对比题目');

  const preloadedSuites = [...new Set([...preloaded.values()].map((d) => d?.suite).filter(Boolean))];
  const effectiveSuite = routeReq.suite || (!routeReq.task && preloadedSuites.length === 1 ? preloadedSuites[0] : null);

  const queryParts = ['task=' + encodeURIComponent(taskName)];
  if (effectiveSuite) queryParts.push('suite=' + encodeURIComponent(effectiveSuite));
  if (routeReq.model) queryParts.push('model=' + encodeURIComponent(routeReq.model));
  const picks = [...(routeReq.picks || [])];
  if (routeReq.job && routeReq.trial) picks.push({ job: routeReq.job, trial: routeReq.trial });
  if (picks.length) queryParts.push('picks=' + encodeURIComponent(JSON.stringify(picks)));
  let indexError = null;
  let indexData = await api(withPrice('/api/task-traces?' + queryParts.join('&'))).catch((err) => {
    indexError = err;
    return null;
  });
  const groups = (indexData?.groups || []).map((g) => ({ ...g, trials: [...g.trials] }));

  for (const g of groups) {
    for (const t of g.trials) {
      const k = traceKey(t.job, t.trial);
      const d = preloaded.get(k);
      if (d && d.row?.status === t.status && (d.steps || []).length === (t.step_count ?? (t.spans || []).length)) {
        traceCacheSet(cacheKeyOf(t.job, t.trial, t), d);
      }
    }
  }

  state.live = groups.some((g) => g.trials.some((t) => t.status === 'running'));
  $('#title').textContent = '轨迹对比 · ' + taskName;
  const availableSuites = indexData?.suites || [];
  const visibleSuites = [...new Set(groups.map((g) => g.suite).filter(Boolean))];
  const multiSuite = visibleSuites.length > 1;
  const activeSuiteLabel = effectiveSuite
    ? (availableSuites.find((s) => s.id === effectiveSuite)?.name || groups.find((g) => g.suite === effectiveSuite)?.suite_name || effectiveSuite)
    : (multiSuite ? '全部评测集' : groups.find((g) => g.suite_name)?.suite_name);
  crumbs([{ text: 'Profiles', href: '#/' }, { text: '多维轨迹对比' }, activeSuiteLabel ? { text: activeSuiteLabel } : null, { text: taskName }].filter(Boolean));
  if (!groups.length) {
    if (effectiveSuite && availableSuites.length) {
      return panel('多维轨迹对比', taskName, h('div', { class: 'empty' },
        h('div', { text: `评测集「${activeSuiteLabel || effectiveSuite}」下没有题目「${taskName}」的轨迹记录。` }),
        h('div', { style: 'margin-top:10px;display:flex;gap:8px;justify-content:center;flex-wrap:wrap' },
          h('a', { class: 'button accent sm', href: taskTraceHref(taskName, { model: routeReq.model }), text: '查看全部评测集' }),
          ...availableSuites.map((s) => h('a', { class: 'button sm', href: taskTraceHref(taskName, { suite: s.id, model: routeReq.model }), text: s.name })))));
    }
    if (indexError && indexError.message && indexError.message !== 'no such task') {
      throw indexError;
    }
    return panel('多维轨迹对比', taskName, h('div', { class: 'empty', text: `没有找到题目「${taskName}」的轨迹记录。` }));
  }

  const stateKey = location.hash;
  if (!state.traceState[stateKey]) {
    const defaults = defaultTraceSelection(groups, routeReq);
    state.traceState[stateKey] = {
      picks: defaults.picks,
      harnessFilter: defaults.harnessFilter,
      scale: 'step',
      catFilter: 'all',
      searchQuery: '',
      subTab: 'steps',
      syncStep: true,
      errOnly: false,
      expandOutputs: false,
      activeStepId: null,
      scrollTargetStep: null,
      colScroll: {},
    };
  }
  const viewState = state.traceState[stateKey];
  if (!viewState.colScroll) viewState.colScroll = {};
  if (!viewState.catFilter) viewState.catFilter = 'all';
  if (typeof viewState.searchQuery !== 'string') viewState.searchQuery = '';
  if (typeof document !== 'undefined' && document.querySelectorAll) {
    for (const el of document.querySelectorAll('#app .tc-steps[data-col-key]')) {
      viewState.colScroll[el.dataset.colKey] = el.scrollTop;
    }
  }
  const entryByKey = new Map();
  const groupColors = new Map();
  groups.forEach((g, idx) => {
    groupColors.set(g.id, profileColor(idx));
    for (const t of g.trials) entryByKey.set(traceKey(t.job, t.trial), { group: g, trial: t, color: profileColor(idx) });
  });
  viewState.picks = viewState.picks.filter((p) => entryByKey.has(traceKey(p.job, p.trial)));
  if (!viewState.picks.length) {
    viewState.picks = defaultTraceSelection(groups, routeReq).picks;
  }
  if (viewState.harnessFilter !== 'all' && !groups.some((g) => g.id === viewState.harnessFilter)) {
    viewState.harnessFilter = 'all';
  }

  const tasks = indexData?.tasks || [taskName];
  const taskIdx = tasks.indexOf(taskName);
  const prevTask = taskIdx > 0 ? tasks[taskIdx - 1] : null;
  const nextTask = taskIdx >= 0 && taskIdx < tasks.length - 1 ? tasks[taskIdx + 1] : null;
  const switchTask = (nextName, nextSuite = effectiveSuite) => {
    location.hash = taskTraceHref(nextName, {
      mode: viewState.harnessFilter !== 'all' ? 'intra' : routeReq.mode,
      jobs: routeReq.jobs,
      suite: nextSuite || null,
      model: routeReq.model,
    });
  };

  const failedLoads = new Map();

  return localView((redraw, viewRoot) => {
    const missing = viewState.picks.filter((p) => {
      const meta = entryByKey.get(traceKey(p.job, p.trial));
      const ck = cacheKeyOf(p.job, p.trial, meta?.trial);
      return !state.traceTrialCache.has(ck) && !failedLoads.has(ck);
    });
    if (missing.length) {
      Promise.all(missing.map((p) => {
        const meta = entryByKey.get(traceKey(p.job, p.trial));
        return loadTrial(p.job, p.trial, meta?.trial).catch((err) => {
          failedLoads.set(cacheKeyOf(p.job, p.trial, meta?.trial), err.message || '读取失败');
        });
      })).then(() => {
        if (state.traceSeq === seq) redraw();
      });
    }

    const pickKeys = viewState.picks.map((p) => traceKey(p.job, p.trial));
    const selectedEntries = viewState.picks.map((p) => {
      const k = traceKey(p.job, p.trial);
      const meta = entryByKey.get(k);
      const ck = cacheKeyOf(p.job, p.trial, meta?.trial);
      return {
        ...p,
        key: k,
        meta,
        detail: state.traceTrialCache.get(ck) || null,
        error: failedLoads.get(ck) || null,
      };
    });

    const setPickToggle = (job, trial) => {
      const k = traceKey(job, trial);
      const idx = pickKeys.indexOf(k);
      if (idx >= 0) {
        if (viewState.picks.length > 1) viewState.picks.splice(idx, 1);
      } else {
        if (viewState.picks.length >= 3) viewState.picks.splice(2, 1);
        viewState.picks.push({ job, trial });
      }
      redraw();
    };
    const makeBaseline = (job, trial) => {
      const k = traceKey(job, trial);
      const rest = viewState.picks.filter((p) => traceKey(p.job, p.trial) !== k);
      viewState.picks = [{ job, trial }, ...rest].slice(0, 3);
      redraw();
    };
    const jumpToStepInPlace = (stepId, colKey = null) => {
      viewState.activeStepId = stepId;
      syncTraceHighlight(viewRoot, stepId, viewState.syncStep, pickKeys);
      const targetId = String(stepId);
      const allCols = viewRoot?.querySelectorAll ? [...viewRoot.querySelectorAll('.tc-steps[data-col-key]')] : [];
      const scopedCols = (!viewState.syncStep && colKey) ? allCols.filter((c) => c.dataset.colKey === colKey) : allCols;
      for (const col of scopedCols) {
        const stepsInCol = col.querySelectorAll ? [...col.querySelectorAll('.tc-step[data-step-id]')] : [];
        for (const el of stepsInCol) {
          if (el.dataset.stepId === targetId) el.scrollIntoView?.({ block: 'nearest', behavior: 'smooth' });
        }
      }
    };
    const ensurePickedAndJump = (job, trial, stepId) => {
      const k = traceKey(job, trial);
      if (pickKeys.includes(k) && viewState.subTab === 'steps') {
        jumpToStepInPlace(stepId, k);
        return;
      }
      if (!pickKeys.includes(k)) {
        if (viewState.picks.length >= 3) viewState.picks.splice(2, 1);
        viewState.picks.push({ job, trial });
      }
      viewState.activeStepId = stepId;
      viewState.scrollTargetStep = stepId;
      viewState.subTab = 'steps';
      redraw();
    };

    const allTrials = groups.flatMap((g) => g.trials.map((t) => ({ group: g, trial: t })));
    const hasCross = groups.length >= 2;
    const multiAttemptGroup = (viewState.harnessFilter !== 'all' && groups.find((g) => g.id === viewState.harnessFilter && g.trials.length >= 2))
      || (selectedEntries[0]?.meta?.group?.trials?.length >= 2 && selectedEntries[0].meta.group)
      || groups.find((g) => g.trials.length >= 2)
      || null;
    const fastestPass = [...allTrials].filter((x) => x.trial.status === 'pass')
      .sort((a, b) => (a.trial.elapsed_s ?? Infinity) - (b.trial.elapsed_s ?? Infinity))[0] || null;
    const firstNonPass = allTrials.find((x) => x.trial.status === 'fail' || x.trial.status === 'timeout') || null;
    const hasPassFail = Boolean(fastestPass && firstNonPass);

    const isIntraView = viewState.harnessFilter !== 'all';
    const taskPicker = tasks.length > 1 ? h('select', {
      class: 'tc-select',
      'aria-label': '切换题目',
      onchange: (e) => switchTask(e.target.value),
    }, tasks.map((name) => h('option', { value: name, selected: name === taskName, text: name }))) : h('span', { class: 'mono', text: taskName });
    const suitePicker = availableSuites.length > 1 ? h('select', {
      class: 'tc-select',
      'aria-label': '按评测集筛选',
      onchange: (e) => switchTask(taskName, e.target.value || null),
    }, h('option', { value: '', selected: !effectiveSuite, text: `全部评测集 (${availableSuites.length})` }),
    ...availableSuites.map((s) => h('option', { value: s.id, selected: s.id === effectiveSuite, text: s.name }))) : null;

    const topBar = h('section', { class: 'tc-bar' },
      h('div', { class: 'tc-bar-left' },
        taskPicker,
        tasks.length > 1 ? h('button', { type: 'button', class: 'button sm', disabled: !prevTask, onclick: () => prevTask && switchTask(prevTask) }, '← 上一题') : null,
        tasks.length > 1 ? h('button', { type: 'button', class: 'button sm', disabled: !nextTask, onclick: () => nextTask && switchTask(nextTask) }, '下一题 →') : null,
        suitePicker || (activeSuiteLabel ? h('span', { class: 'tag', text: activeSuiteLabel }) : null),
        h('span', { class: 'tag', text: `${groups.length} 组 · ${allTrials.length} 次运行` })),
      h('div', { class: 'tc-bar-right' },
        h('button', {
          type: 'button',
          class: 'button sm' + (!isIntraView && hasCross ? ' accent' : ''),
          disabled: !hasCross,
          onclick: () => {
            viewState.harnessFilter = 'all';
            viewState.picks = groups.slice(0, 3).map((g) => representativeTrial(g.trials)).filter(Boolean).map((t) => ({ job: t.job, trial: t.trial }));
            redraw();
          },
        }, '跨 Harness 对比'),
        h('button', {
          type: 'button',
          class: 'button sm' + (isIntraView ? ' accent' : ''),
          disabled: !multiAttemptGroup,
          onclick: () => {
            if (!multiAttemptGroup) return;
            viewState.harnessFilter = multiAttemptGroup.id;
            viewState.picks = pickContrastTrials(multiAttemptGroup.trials, 3, null);
            redraw();
          },
        }, multiAttemptGroup ? `同 Harness 多次尝试 (${multiAttemptGroup.trials.length})` : '同 Harness 多次尝试'),
        h('button', {
          type: 'button',
          class: 'button sm',
          disabled: !hasPassFail,
          onclick: () => {
            if (!hasPassFail) return;
            viewState.harnessFilter = 'all';
            viewState.picks = [
              { job: fastestPass.trial.job, trial: fastestPass.trial.trial },
              { job: firstNonPass.trial.job, trial: firstNonPass.trial.trial },
            ];
            redraw();
          },
        }, '通过 vs 失败')));

    const visibleGroups = viewState.harnessFilter === 'all' ? groups : groups.filter((g) => g.id === viewState.harnessFilter);
    const visibleTrials = visibleGroups.flatMap((g) => g.trials.map((t) => ({ group: g, trial: t, available: trialHasTrace(t), beh: trialBehavior(t) })));
    const analyzedTrials = visibleTrials.filter((x) => x.available && x.beh);
    const missingTraceCount = visibleTrials.length - analyzedTrials.length;
    const visibleSpans = analyzedTrials.flatMap((x) => x.trial.spans || []);
    const hasTimedSpans = visibleSpans.some((s) => typeof s.elapsed_ms === 'number' && s.elapsed_ms > 0);
    const maxSpanMs = Math.max(1, ...visibleSpans.map((s) => s.elapsed_ms || 0));
    const maxStepCount = Math.max(1, ...analyzedTrials.map((x) => (x.trial.spans || []).length));
    const searchNorm = viewState.searchQuery.trim().toLowerCase();
    const hasFilter = viewState.catFilter !== 'all' || Boolean(searchNorm);

    const catTotals = { read: 0, edit: 0, test: 0, exec: 0, plan: 0, think: 0, error: 0, redundant: 0 };
    let matchedCount = 0;
    for (const sp of visibleSpans) {
      const c = spanCategory(sp);
      const norm = c === 'user' ? 'think' : c;
      if (norm in catTotals) catTotals[norm] += 1;
      if (sp.errors) catTotals.error += 1;
      if (sp.redundant) catTotals.redundant += 1;
      if (hasFilter && spanMatchesFilter(sp, viewState.catFilter, searchNorm)) matchedCount += 1;
    }

    const passTrials = analyzedTrials.filter((x) => x.trial.status === 'pass');
    const failTrials = analyzedTrials.filter((x) => x.trial.status === 'fail' || x.trial.status === 'timeout');
    const avgOf = (list, fn) => list.length ? (list.reduce((a, x) => a + fn(x), 0) / list.length) : 0;
    const fmtAvg = (v) => (Math.round(v * 10) / 10).toString();

    const fileStats = new Map();
    for (const { trial, beh } of analyzedTrials) {
      for (const f of beh.edited_files || []) {
        const entry = fileStats.get(f) || { file: f, pass: 0, fail: 0, other: 0, total: 0 };
        entry.total += 1;
        if (trial.status === 'pass') entry.pass += 1;
        else if (trial.status === 'fail' || trial.status === 'timeout') entry.fail += 1;
        else entry.other += 1;
        fileStats.set(f, entry);
      }
    }
    const topEditedFiles = [...fileStats.values()].sort((a, b) => b.total - a.total || a.file.localeCompare(b.file)).slice(0, 6);
    const topEditedLabels = disambiguatePaths(topEditedFiles.map((fs) => fs.file));

    const symptomRollup = new Map();
    for (const { trial } of visibleTrials) {
      for (const sym of trial.symptoms || []) symptomRollup.set(sym, (symptomRollup.get(sym) || 0) + 1);
    }

    const spanEntries = [];
    const phaseEntries = [];
    const fileChipEntries = [];
    const matchCountEl = h('span', {
      class: 'tc-match-count mono' + (hasFilter ? '' : ' tc-hidden'),
      hidden: !hasFilter,
      text: hasFilter ? `命中 ${matchedCount}/${visibleSpans.length}` : '',
    });
    const clearFilterBtn = h('button', {
      type: 'button',
      class: 'button sm' + (hasFilter ? '' : ' tc-hidden'),
      hidden: !hasFilter,
      onclick: () => {
        const hadCat = viewState.catFilter !== 'all';
        viewState.catFilter = 'all';
        viewState.searchQuery = '';
        searchInput.value = '';
        if (hadCat) redraw();
        else applyFilterInPlace();
      },
    }, '清空筛选');

    const applyFilterInPlace = () => {
      const q = viewState.searchQuery.trim().toLowerCase();
      const active = viewState.catFilter !== 'all' || Boolean(q);
      let hits = 0;
      for (const sp of visibleSpans) {
        if (active && spanMatchesFilter(sp, viewState.catFilter, q)) hits += 1;
      }
      for (const { el, sp } of spanEntries) {
        const m = !active || spanMatchesFilter(sp, viewState.catFilter, q);
        el.classList.toggle('match', active && m);
        el.classList.toggle('dim', active && !m);
      }
      for (const { el, ph } of phaseEntries) {
        const m = !active || ph.spans.some((s) => spanMatchesFilter(s, viewState.catFilter, q));
        el.classList.toggle('match', active && m);
        el.classList.toggle('dim', active && !m);
        const target = pickPhaseJumpStep(ph, viewState.catFilter, q);
        if (target) el.setAttribute('data-step-id', String(target.id));
      }
      for (const { el, file } of fileChipEntries) {
        el.classList.toggle('on', Boolean(q) && q === file.toLowerCase());
      }
      matchCountEl.textContent = active ? `命中 ${hits}/${visibleSpans.length}` : '';
      matchCountEl.classList.toggle('tc-hidden', !active);
      clearFilterBtn.classList.toggle('tc-hidden', !active);
      if (active) {
        matchCountEl.removeAttribute('hidden');
        clearFilterBtn.removeAttribute('hidden');
      } else {
        matchCountEl.setAttribute('hidden', '');
        clearFilterBtn.setAttribute('hidden', '');
      }
    };

    const insightCards = [];
    if (passTrials.length && failTrials.length) {
      const noEditFails = failTrials.filter((x) => !x.beh.has_edit).length;
      const noTestFails = failTrials.filter((x) => !x.beh.has_test).length;
      const hintParts = [];
      if (noEditFails) hintParts.push(`${noEditFails} 条失败轨迹未改文件`);
      if (noTestFails) hintParts.push(`${noTestFails} 条失败轨迹未跑测试`);
      insightCards.push(h('div', { class: 'tc-insight-block' },
        h('span', { class: 'tc-insight-label', text: '通过 vs 失败行为均值' }),
        h('div', { class: 'tc-insight-rows' },
          h('span', { class: 'tc-insight-stat pos', text: `通过(${passTrials.length}): 均 ${fmtAvg(avgOf(passTrials, (x) => (x.trial.spans || []).length))} 步 · 读 ${fmtAvg(avgOf(passTrials, (x) => x.beh.counts.read || 0))} · 改 ${fmtAvg(avgOf(passTrials, (x) => x.beh.edit_steps ?? x.beh.counts.edit ?? 0))} · 测 ${fmtAvg(avgOf(passTrials, (x) => x.beh.test_steps ?? x.beh.counts.test ?? 0))} · 错 ${fmtAvg(avgOf(passTrials, (x) => x.beh.error_steps || 0))}` }),
          h('span', { class: 'tc-insight-stat neg', text: `失败(${failTrials.length}): 均 ${fmtAvg(avgOf(failTrials, (x) => (x.trial.spans || []).length))} 步 · 读 ${fmtAvg(avgOf(failTrials, (x) => x.beh.counts.read || 0))} · 改 ${fmtAvg(avgOf(failTrials, (x) => x.beh.edit_steps ?? x.beh.counts.edit ?? 0))} · 测 ${fmtAvg(avgOf(failTrials, (x) => x.beh.test_steps ?? x.beh.counts.test ?? 0))} · 错 ${fmtAvg(avgOf(failTrials, (x) => x.beh.error_steps || 0))}` }),
          hintParts.length ? h('span', { class: 'tag warn', text: hintParts.join(' · ') }) : null)));
    } else if (analyzedTrials.length) {
      insightCards.push(h('div', { class: 'tc-insight-block' },
        h('span', { class: 'tc-insight-label', text: '行为概览' }),
        h('span', { class: 'tc-insight-stat', text: `${analyzedTrials.length} 条泳道 · 均 ${fmtAvg(avgOf(analyzedTrials, (x) => (x.trial.spans || []).length))} 步 · 读 ${fmtAvg(avgOf(analyzedTrials, (x) => x.beh.counts.read || 0))} · 改 ${fmtAvg(avgOf(analyzedTrials, (x) => x.beh.edit_steps ?? x.beh.counts.edit ?? 0))} · 测 ${fmtAvg(avgOf(analyzedTrials, (x) => x.beh.test_steps ?? x.beh.counts.test ?? 0))} · 错 ${fmtAvg(avgOf(analyzedTrials, (x) => x.beh.error_steps || 0))}` })));
    }
    if (missingTraceCount > 0) {
      insightCards.push(h('div', { class: 'tc-insight-block' },
        h('span', { class: 'tc-insight-label', text: '轨迹覆盖' }),
        h('span', { class: 'tag warn', text: `${missingTraceCount} 条轨迹明细不可用（已排除行为统计）` })));
    }
    if (topEditedFiles.length) {
      insightCards.push(h('div', { class: 'tc-insight-block' },
        h('span', { class: 'tc-insight-label', text: '改写热点文件（点击定位）' }),
        h('div', { class: 'tc-insight-chips' }, topEditedFiles.map((fs) => {
          const active = searchNorm === fs.file.toLowerCase();
          const detail = (fs.pass || fs.fail) ? ` ${fs.pass}✓/${fs.fail}✗` : ` ×${fs.total}`;
          const chip = h('button', {
            type: 'button',
            class: 'tc-file-chip' + (active ? ' on' : ''),
            'data-file': fs.file,
            title: `点击筛选涉及 ${fs.file} 的步骤`,
            onclick: () => {
              const isOn = viewState.searchQuery.trim().toLowerCase() === fs.file.toLowerCase();
              viewState.searchQuery = isOn ? '' : fs.file;
              searchInput.value = viewState.searchQuery;
              applyFilterInPlace();
            },
          }, h('span', { class: 'mono', text: topEditedLabels.get(fs.file) || fs.file }), h('span', { class: 'muted mono', text: detail }));
          fileChipEntries.push({ el: chip, file: fs.file });
          return chip;
        }))));
    }
    if (symptomRollup.size) {
      insightCards.push(h('div', { class: 'tc-insight-block' },
        h('span', { class: 'tc-insight-label', text: '异常信号' }),
        h('div', { class: 'tc-insight-chips' }, [...symptomRollup.entries()].map(([sym, cnt]) =>
          h('span', { class: 'tag warn', title: (SYMPTOMS[sym] || [sym, sym])[1], text: `${(SYMPTOMS[sym] || [sym])[0]} ×${cnt}` })))));
    }
    const insightsStrip = insightCards.length ? h('div', { class: 'tc-insights' }, ...insightCards) : null;

    const groupChips = h('div', { class: 'chips', style: 'padding:0' },
      h('button', {
        type: 'button',
        class: 'chip',
        'aria-pressed': String(viewState.harnessFilter === 'all'),
        onclick: () => { viewState.harnessFilter = 'all'; redraw(); },
      }, '全部 Harness ', h('span', { class: 'mono faint', text: String(allTrials.length) })),
      ...groups.map((g) => h('button', {
        type: 'button',
        class: 'chip',
        'aria-pressed': String(viewState.harnessFilter === g.id),
        onclick: () => {
          viewState.harnessFilter = viewState.harnessFilter === g.id ? 'all' : g.id;
          if (viewState.harnessFilter !== 'all') {
            const groupKeys = new Set(g.trials.map((t) => traceKey(t.job, t.trial)));
            if (!viewState.picks.some((p) => groupKeys.has(traceKey(p.job, p.trial)))) {
              viewState.picks = pickContrastTrials(g.trials, 3, null);
            }
          }
          redraw();
        },
      }, h('i', { class: 'dot round', style: `background:${groupColors.get(g.id)};margin-right:5px` }),
      multiSuite && g.suite_name ? `${g.label} · ${g.suite_name} ` : `${g.label} `,
      h('span', { class: 'mono faint', text: `${g.passed}/${g.valid || g.total}` }))));

    const scaleToggle = h('div', { class: 'filters' },
      h('button', { type: 'button', class: viewState.scale === 'step' ? 'on' : null, onclick: () => { viewState.scale = 'step'; redraw(); } }, '按步骤对齐'),
      h('button', { type: 'button', class: viewState.scale === 'phase' ? 'on' : null, onclick: () => { viewState.scale = 'phase'; redraw(); } }, '按阶段全景'),
      h('button', { type: 'button', class: viewState.scale === 'time' ? 'on' : null, onclick: () => { viewState.scale = 'time'; redraw(); } },
        hasTimedSpans ? '按工具耗时比例' : '按工具密度比例'));

    const catFilterChips = h('div', { class: 'tc-cat-filters' },
      h('button', {
        type: 'button',
        class: 'tc-cat-chip' + (viewState.catFilter === 'all' ? ' on' : ''),
        onclick: () => { viewState.catFilter = 'all'; redraw(); },
      }, '全部 ', h('span', { class: 'mono faint', text: String(visibleSpans.length) })),
      ...TRACE_CATS.map((cat) => h('button', {
        type: 'button',
        class: `tc-cat-chip cat-${cat.id}` + (viewState.catFilter === cat.id ? ' on' : ''),
        onclick: () => { viewState.catFilter = viewState.catFilter === cat.id ? 'all' : cat.id; redraw(); },
      }, h('i', { class: 'tc-cat-dot', style: `background:${cat.color}` }), cat.label + ' ', h('span', { class: 'mono faint', text: String(catTotals[cat.id] || 0) }))),
      catTotals.error ? h('button', {
        type: 'button',
        class: 'tc-cat-chip cat-error' + (viewState.catFilter === 'error' ? ' on' : ''),
        onclick: () => { viewState.catFilter = viewState.catFilter === 'error' ? 'all' : 'error'; redraw(); },
      }, '仅报错 ', h('span', { class: 'mono', text: String(catTotals.error) })) : null,
      catTotals.redundant ? h('button', {
        type: 'button',
        class: 'tc-cat-chip cat-dup' + (viewState.catFilter === 'redundant' ? ' on' : ''),
        onclick: () => { viewState.catFilter = viewState.catFilter === 'redundant' ? 'all' : 'redundant'; redraw(); },
      }, '仅重复 ', h('span', { class: 'mono', text: String(catTotals.redundant) })) : null);

    let composing = false;
    const searchInput = h('input', {
      type: 'text',
      class: 'tc-search',
      placeholder: '搜索命令 / 文件 / 报错…',
      'aria-label': '搜索轨迹步骤',
      'data-focus-key': 'tc-search',
      value: viewState.searchQuery,
      oncompositionstart: () => { composing = true; },
      oncompositionend: (e) => {
        composing = false;
        viewState.searchQuery = e.target.value;
        applyFilterInPlace();
      },
      oninput: (e) => {
        viewState.searchQuery = e.target.value;
        if (!composing && !e.isComposing) applyFilterInPlace();
      },
    });
    searchInput.value = viewState.searchQuery;
    const searchBox = h('div', { class: 'tc-search-wrap' }, searchInput, matchCountEl, clearFilterBtn);

    const rulerTicks = viewState.scale === 'step'
      ? Array.from({ length: Math.min(7, maxStepCount) }, (_, i) => h('span', { style: 'width:172px', text: `Step #${i + 1}` }))
      : viewState.scale === 'phase'
        ? [h('span', { style: 'width:auto;border-left:0;padding-left:0', text: '连续同类动作已自动合并为阶段，色块长度按步数比例；点击任一阶段直达命中步（无筛选时为首个报错步或首步）' })]
        : hasTimedSpans
          ? [0, 0.25, 0.5, 0.75, 1].map((f) => h('span', { style: 'width:160px', text: msf(maxSpanMs * f) }))
          : [1, 2, 3, 4].map((n) => h('span', { style: 'width:150px', text: `${n} 工具/步` }));

    const laneNodes = [h('div', { class: 'tc-ruler' },
      h('div', { class: 'tc-ruler-left', text: `已选 ${viewState.picks.length} / 3 条进入下方深读（点槽位增删）` }),
      h('div', { class: 'tc-ruler-ticks' }, ...rulerTicks))];

    for (const g of visibleGroups) {
      const col = groupColors.get(g.id);
      laneNodes.push(h('div', { class: 'tc-group-hd' },
        h('div', { class: 'tc-group-title' },
          h('i', { class: 'dot round', style: `background:${col}` }),
          h('b', { text: g.label }),
          g.version_label ? h('span', { class: 'tag mono', text: g.version_label }) : null,
          multiSuite && g.suite_name ? h('span', { class: 'tag', text: g.suite_name }) : null,
          g.model ? h('span', { class: 'muted mono', text: g.model }) : null,
          h('span', { class: 'muted', text: `${g.passed}/${g.valid || g.total} 通过 · 共 ${g.trials.length} 条泳道` })),
        g.trials.length >= 2 ? h('button', {
          type: 'button',
          class: 'button sm',
          onclick: () => {
            viewState.harnessFilter = g.id;
            viewState.picks = pickContrastTrials(g.trials, 3, null);
            redraw();
          },
        }, `对比此 Harness 多次尝试 (${g.trials.length})`) : null));

      for (const t of g.trials) {
        const k = traceKey(t.job, t.trial);
        const slotIdx = pickKeys.indexOf(k);
        const isBase = slotIdx === 0;
        const slotText = isBase ? '基准' : slotIdx > 0 ? `#${slotIdx + 1}` : '+';
        const available = trialHasTrace(t);
        const beh = trialBehavior(t);
        const spans = available ? (t.spans || []) : [];
        let trackItems = [];

        if (available && viewState.scale === 'phase') {
          const phases = compressSpansToPhases(spans);
          const totalLaneSteps = Math.max(1, spans.length);
          trackItems = phases.map((ph) => {
            const catInfo = ph.category === 'user'
              ? { label: '任务', short: '任' }
              : (TRACE_CAT_MAP[ph.category] || { label: ph.category, short: '?' });
            const cssCat = ph.category === 'user' ? 'think' : ph.category;
            const jumpTarget = pickPhaseJumpStep(ph, viewState.catFilter, searchNorm);
            const anyMatch = !hasFilter || ph.spans.some((s) => spanMatchesFilter(s, viewState.catFilter, searchNorm));
            const isActive = slotIdx >= 0 && ph.spans.some((s) => s.id === viewState.activeStepId);
            const widthPx = Math.max(66, Math.round((ph.count / totalLaneSteps) * 620));
            const rangeText = ph.count > 1 ? `#${ph.spans[0].id}-${ph.spans[ph.spans.length - 1].id}` : `#${ph.spans[0].id}`;
            const subFiles = ph.files.length ? ph.files : ph.attempted_files;
            const subLine = subFiles.length ? subFiles.slice(0, 2).join(', ') : spanDisplayText(ph.spans[0]);
            const tipLines = [
              `${rangeText} · ${catInfo.label} ×${ph.count}${ph.errors ? ` · ${ph.errors} 错` : ''}${ph.redundant ? ` · ${ph.redundant} 重` : ''}`,
              ...ph.spans.slice(0, 8).map((s) => `  #${s.id} ${spanDisplayText(s)}${s.errors ? ' [错]' : ''}`),
              ph.spans.length > 8 ? `  … 其余 ${ph.spans.length - 8} 步` : null,
            ].filter(Boolean);
            const phaseBtn = h('button', {
              type: 'button',
              class: `tc-phase cat-${cssCat}` + (ph.errors ? ' has-err' : '') + (hasFilter ? (anyMatch ? ' match' : ' dim') : '') + (isActive ? ' active' : ''),
              'data-step-id': String(jumpTarget.id),
              'data-step-ids': ph.spans.map((s) => String(s.id)).join(','),
              'data-trial-key': k,
              style: `width:${widthPx}px`,
              title: tipLines.join('\n'),
              onclick: () => {
                const liveTarget = pickPhaseJumpStep(ph, viewState.catFilter, viewState.searchQuery.trim().toLowerCase());
                ensurePickedAndJump(t.job, t.trial, liveTarget.id);
              },
            },
            h('span', { class: 'tc-sp-top' },
              h('span', { class: 'tc-sp-id', text: `${catInfo.short}×${ph.count}` }),
              ph.errors ? h('span', { class: 'tc-sp-flag err', text: `${ph.errors}错` }) : null,
              ph.redundant ? h('span', { class: 'tc-sp-flag dup', text: `${ph.redundant}重` }) : null),
            h('span', { class: 'tc-sp-sub', text: subLine }));
            phaseEntries.push({ el: phaseBtn, ph });
            return phaseBtn;
          });
        } else if (available) {
          trackItems = spans.map((sp) => {
            const cat = spanCategory(sp);
            const normCat = cat === 'user' ? 'think' : cat;
            const catShort = cat === 'user' ? '任' : (TRACE_CAT_MAP[normCat]?.short || '·');
            const widthPx = viewState.scale === 'step'
              ? 168
              : hasTimedSpans
                ? Math.round(126 + 150 * Math.sqrt((sp.elapsed_ms || 0) / maxSpanMs))
                : Math.min(256, 140 + Math.max(0, (sp.tool_count || 1) - 1) * 34);
            const isActive = slotIdx >= 0 && viewState.activeStepId === sp.id;
            const matched = !hasFilter || spanMatchesFilter(sp, viewState.catFilter, searchNorm);
            const display = spanDisplayText(sp);
            const spanBtn = h('button', {
              type: 'button',
              class: `tc-span sp-${sp.kind} cat-${normCat}` + (sp.errors ? ' has-err' : '') + (sp.redundant ? ' is-dup' : '') + (hasFilter ? (matched ? ' match' : ' dim') : '') + (isActive ? ' active' : ''),
              'data-step-id': String(sp.id),
              'data-trial-key': k,
              style: `width:${widthPx}px`,
              title: spanTooltip(sp),
              onclick: () => ensurePickedAndJump(t.job, t.trial, sp.id),
            },
            h('span', { class: 'tc-sp-top' },
              h('span', { class: 'tc-sp-id', text: `#${sp.id} ${catShort}` }),
              sp.errors ? h('span', { class: 'tc-sp-flag err', text: sp.error_kind === 'usage' ? '参错' : '错' }) : null,
              sp.redundant ? h('span', { class: 'tc-sp-flag dup', text: '重' }) : null,
              sp.elapsed_ms != null ? h('span', { class: 'tc-sp-ms', text: msf(sp.elapsed_ms) }) : null),
            h('span', { class: 'tc-sp-sub', text: display }));
            spanEntries.push({ el: spanBtn, sp });
            return spanBtn;
          });
        }

        const dnaChips = [];
        if (!available || !beh) {
          dnaChips.push(h('span', { class: 'tc-dna unavail', title: t.trace_error || '轨迹明细不可用', text: '明细不可用' }));
        } else {
          for (const cat of ['read', 'edit', 'test', 'exec', 'plan']) {
            const n = cat === 'edit' ? (beh.edit_steps ?? beh.counts?.edit ?? 0) : cat === 'test' ? (beh.test_steps ?? beh.counts?.test ?? 0) : (beh.counts?.[cat] || 0);
            if (n > 0) dnaChips.push(h('span', { class: `tc-dna cat-${cat}`, text: `${TRACE_CAT_MAP[cat].short}${n}` }));
          }
          if (beh.error_steps > 0) dnaChips.push(h('span', { class: 'tc-dna err', text: `错${beh.error_steps}` }));
          if (beh.redundant_calls > 0) dnaChips.push(h('span', { class: 'tc-dna dup', text: `重${beh.redundant_calls}` }));
        }
        if ((t.symptoms || []).length) {
          const firstSym = t.symptoms[0];
          dnaChips.push(h('span', { class: 'tc-dna sym', title: (SYMPTOMS[firstSym] || [firstSym, firstSym])[1], text: (SYMPTOMS[firstSym] || [firstSym])[0] }));
        }

        const verifyBtn = h('button', {
          type: 'button',
          class: 'tc-span sp-verify s-' + t.status,
          title: '查看判分单测对比',
          text: traceVerifierTag(t),
          onclick: () => {
            if (slotIdx < 0) setPickToggle(t.job, t.trial);
            viewState.subTab = 'tests';
            redraw();
          },
        });
        laneNodes.push(h('div', { class: 'tc-lane' + (isBase ? ' picked-base' : slotIdx > 0 ? ' picked' : '') },
          h('div', { class: 'tc-lane-meta' },
            h('div', { class: 'tc-lane-row' },
              h('div', { class: 'tc-lane-id' },
                h('button', {
                  type: 'button',
                  class: 'tc-slot' + (isBase ? ' base' : slotIdx > 0 ? ' on' : ''),
                  title: slotIdx >= 0 ? '移出下方对比' : '加入下方对比',
                  text: slotText,
                  onclick: () => setPickToggle(t.job, t.trial),
                }),
                slotIdx > 0 ? h('button', { type: 'button', class: 'tc-base-btn', title: '设为第 1 列基准', text: '设基准', onclick: () => makeBaseline(t.job, t.trial) }) : null,
                h('i', { class: 'attempt-sq s-' + t.status, title: STATUS[t.status] || t.status }),
                h('span', { class: 'mono', text: `${traceTrialLabel(g, t)} ${STATUS[t.status] || t.status}` })),
              h('span', { class: 'tc-lane-stat', text: `${int(t.turns)}轮 · ${compact(t.total_tokens)} · ${dur(t.lifecycle ? t.lifecycle.total_s : t.elapsed_s)}` })),
            dnaChips.length ? h('div', { class: 'tc-lane-dna' }, ...dnaChips) : null),
          h('div', { class: 'tc-track' },
            trackItems.length ? trackItems : h('span', { class: 'faint', style: 'font-size:11.5px', text: available ? '无步骤轨迹' : (t.trace_error || '轨迹明细不可用') }),
            verifyBtn)));
      }
    }

    const swimlanePanel = h('section', { class: 'tc-panel' },
      h('div', { class: 'tc-panel-hd' },
        h('h2', {}, '多泳道全景矩阵', h('small', { text: '按动作语义统一跨 Harness 步骤（读/改/测/执/划），支持按类型或关键词筛选、按阶段压缩全局对比' })),
        h('div', { class: 'tc-legend' },
          ...TRACE_CATS.map((cat) => h('span', {}, h('i', { style: `background:${cat.color}` }), cat.label)),
          h('span', {}, h('i', { style: 'background:#eb7c8e' }), '报错'))),
      h('div', { class: 'tc-filter-bar' }, groupChips, scaleToggle),
      h('div', { class: 'tc-analysis-bar' }, catFilterChips, searchBox),
      insightsStrip,
      h('div', { class: 'tc-lanes' }, ...laneNodes));

    const baseDetail = selectedEntries[0]?.detail || null;
    const baseSpansById = new Map((selectedEntries[0]?.meta?.trial?.spans || []).map((sp) => [sp.id, sp]));
    const baseSigs = (baseDetail?.steps || []).map((s) => stepSignature(s, baseSpansById.get(s.id)));

    const renderStepsTab = () => {
      const baseTrial = selectedEntries[0]?.meta?.trial || baseDetail?.row || null;
      const colsNode = h('div', { class: `tc-cols c${Math.max(1, Math.min(3, selectedEntries.length))}` },
        selectedEntries.map((entry, idx) => {
          const g = entry.meta.group;
          const t = entry.meta.trial;
          const d = entry.detail;
          const r = d?.row || t;
          const steps = d?.steps || [];
          const spanById = new Map((t.spans || []).map((sp) => [sp.id, sp]));
          const colHead = h('div', { class: 'tc-col-hd' },
            h('div', { class: 'tc-col-top' },
              h('div', { class: 'tc-col-name' },
                h('i', { class: 'dot round', style: `background:${entry.meta.color}` }),
                h('span', { text: `${g.label} · ${traceTrialLabel(g, t)}` }),
                idx === 0 ? h('span', { class: 'tag warn', text: '基准' }) : null),
              h('div', { style: 'display:flex;gap:6px;align-items:center;flex-wrap:wrap' },
                h('span', { class: 'tag ' + (r.status === 'pass' ? 'pos' : r.status === 'invalid' ? 'warn' : 'neg'), text: traceVerifierTag(r) }),
                symptomFlags(r, 'tag warn'),
                idx > 0 ? h('button', { type: 'button', class: 'button sm', onclick: () => makeBaseline(entry.job, entry.trial) }, '设基准') : null,
                selectedEntries.length > 1 ? h('button', { type: 'button', class: 'button sm', 'aria-label': '移出此列', onclick: () => setPickToggle(entry.job, entry.trial) }, '×') : null)),
            h('div', { class: 'tc-col-sub' },
              g.version_label ? h('span', { class: 'mono', text: g.version_label }) : null,
              multiSuite && g.suite_name ? h('span', { text: g.suite_name }) : null,
              r.model || g.model ? h('span', { class: 'mono', text: r.model || g.model }) : null,
              h('a', { href: `#/job/${encodeURIComponent(entry.job)}/${encodeURIComponent(entry.trial)}`, text: '单次 Trial 详情 ↗' })),
            h('div', { class: 'tc-kpis' },
              h('div', { class: 'tc-kpi' }, h('span', { text: '轮数 / 工具' }), h('b', { text: `${int(r.turns)} / ${int(r.tool_calls)}` })),
              h('div', { class: 'tc-kpi' }, h('span', { text: '总 Token' }), h('b', { text: compact(r.total_tokens) }),
                idx > 0 ? traceDeltaNode(r.total_tokens, baseTrial?.total_tokens, true) : null),
              h('div', { class: 'tc-kpi' }, h('span', { text: '用时' }), h('b', { text: dur(r.lifecycle ? r.lifecycle.total_s : r.elapsed_s) }),
                idx > 0 ? traceDeltaNode(r.lifecycle ? r.lifecycle.total_s : r.elapsed_s, baseTrial?.lifecycle ? baseTrial.lifecycle.total_s : baseTrial?.elapsed_s, true) : null),
              h('div', { class: 'tc-kpi' }, h('span', { text: '估算成本' }), h('b', { text: usd(r.cost_usd) }),
                idx > 0 ? traceDeltaNode(r.cost_usd, baseTrial?.cost_usd, true) : null)));

          if (entry.error) {
            return h('div', { class: 'tc-col' }, colHead, h('div', { class: 'empty flag', text: '读取轨迹失败：' + entry.error }));
          }
          if (!d) {
            return h('div', { class: 'tc-col' }, colHead, h('div', { class: 'empty', text: '正在加载轨迹详情…' }));
          }

          const stepMeta = steps.map((s, si) => {
            const sp = spanById.get(s.id) || null;
            const hasErr = (s.observations || []).some((o) => o.is_error) || Boolean(sp?.errors);
            const sig = stepSignature(s, sp);
            const isDiv = idx > 0 && baseSigs.length > 0 && si < baseSigs.length && sig !== baseSigs[si];
            return { s, sp, si, hasErr, isDiv };
          });

          const minimap = steps.length ? h('div', { class: 'tc-minimap' }, stepMeta.map(({ s, sp, hasErr, isDiv }) => {
            const text = spanDisplayText(sp);
            const cat = sp ? spanCategory(sp) : 'think';
            const normCat = cat === 'user' ? 'think' : cat;
            const isAct = viewState.syncStep && viewState.activeStepId === s.id;
            return h('button', {
              type: 'button',
              class: `tc-mini-pill cat-${normCat}` + (hasErr ? ' err' : isDiv ? ' div' : '') + (isAct ? ' act' : ''),
              'data-step-id': String(s.id),
              title: sp ? spanTooltip(sp) : `#${s.id}`,
              text: text ? `#${s.id} ${text}` : `#${s.id}`,
              onclick: () => jumpToStepInPlace(s.id, entry.key),
            });
          })) : null;

          const filtered = stepMeta.filter(({ hasErr, isDiv }) => !viewState.errOnly || hasErr || isDiv);
          const stepCards = filtered.map(({ s, sp, hasErr, isDiv }) => {
            const isAct = viewState.syncStep && viewState.activeStepId === s.id;
            const ids = new Set((s.tool_calls || []).map((c) => c.id));
            const unmatched = (s.observations || []).filter((o) => !ids.has(o.call));
            const toolNodes = (s.tool_calls || []).map((call) => {
              const obs = (s.observations || []).filter((o) => o.call === call.id);
              const callErr = obs.some((o) => o.is_error) || Boolean(call.is_error);
              const argText = call.arguments || '';
              const renderBlock = (label, text, isError) => {
                if (!text) return null;
                const longText = !viewState.expandOutputs && text.length > 320;
                if (longText) {
                  return h('details', { class: isError ? 'obs error' : 'obs', 'data-key': `${entry.key}-${s.id}-${call.id}-${label}` },
                    h('summary', { text: `${label}（${text.length} 字符，点击展开）` }),
                    h('pre', { class: 'tc-pre' + (isError ? ' err' : ''), text }));
                }
                return h('pre', { class: 'tc-pre' + (isError ? ' err' : ''), text });
              };
              const callTags = [];
              if (callErr) {
                callTags.push(call.error_kind === 'usage' ? '参数错' : call.error_kind === 'command_exit' ? '退出错' : '错误');
                if (call.recovered) callTags.push('已恢复');
              }
              if (call.redundant) callTags.push('重复');
              return h('div', { style: 'display:grid;gap:4px' },
                h('div', { style: 'display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap' },
                  h('span', { class: 'tc-tool-pill' + (callErr ? ' err' : ''), text: call.name + (call.elapsed_ms != null ? ' · ' + msf(call.elapsed_ms) : '') + (callTags.length ? ' · ' + callTags.join(' / ') : '') })),
                renderBlock('参数', argText, false),
                ...obs.map((o) => renderBlock(o.is_error ? '错误输出' : '输出', o.content, o.is_error)));
            });
            const srcLabel = s.source === 'user' ? '任务' : s.source === 'agent' ? 'Agent' : s.source;
            const spCat = sp ? spanCategory(sp) : null;
            const spCatInfo = spCat && spCat !== 'user' ? TRACE_CAT_MAP[spCat] : null;
            return h('article', {
              class: 'tc-step' + (hasErr ? ' err' : isDiv ? ' div' : '') + (isAct ? ' act' : ''),
              'data-step-id': String(s.id),
              onclick: (event) => {
                if (event?.target?.closest?.('details, summary, a, button')) return;
                if (viewState.activeStepId !== s.id) {
                  viewState.activeStepId = s.id;
                  syncTraceHighlight(viewRoot, s.id, viewState.syncStep, pickKeys);
                }
              },
            },
            h('div', { class: 'tc-step-hd' },
              h('span', { class: 'tc-step-id' }, `Step #${s.id} · ${srcLabel}`,
                spCatInfo ? h('span', { class: `tc-dna cat-${spCat}`, text: spCatInfo.label }) : null,
                sp?.summary && sp.summary !== srcLabel ? h('span', { class: 'tc-step-sum mono', text: sp.summary }) : null,
                isDiv ? h('span', { class: 'tag warn', text: '分叉' }) : null,
                hasErr ? h('span', { class: 'tag neg', text: '报错' }) : null)),
            s.message ? h('div', { class: 'tc-step-msg', text: s.message }) : null,
            s.reasoning ? h('details', { class: 'reason', 'data-key': `${entry.key}-reason-${s.id}` },
              h('summary', { text: '思考过程' }), h('pre', { class: 'tc-pre', text: s.reasoning })) : null,
            ...toolNodes,
            ...unmatched.map((o) => h('pre', { class: 'tc-pre' + (o.is_error ? ' err' : ''), text: o.content })));
          });

          const stepList = h('div', {
            class: 'tc-steps',
            'data-col-key': entry.key,
            'data-scroll-key': entry.key,
            onscroll: (e) => { viewState.colScroll[entry.key] = e.currentTarget.scrollTop; },
          },
          d.exception_message ? h('div', { class: 'callout', style: 'margin-bottom:0', text: `${r.exception || 'Exception'}: ${d.exception_message}` }) : null,
          stepCards.length ? stepCards : h('div', { class: 'empty', text: steps.length ? '当前筛选下没有报错或分叉步骤' : '此 Trial 没有记录步骤轨迹' }));
          stepList._restoreScrollTop = viewState.colScroll[entry.key] || 0;

          return h('div', { class: 'tc-col' }, colHead, minimap, stepList);
        }));

      if (viewState.scrollTargetStep !== null) {
        const targetId = String(viewState.scrollTargetStep);
        viewState.scrollTargetStep = null;
        setTimeout(() => {
          const targets = colsNode.querySelectorAll ? [...colsNode.querySelectorAll('.tc-step[data-step-id]')].filter((el) => el.dataset.stepId === targetId) : [];
          for (const el of targets) el.scrollIntoView?.({ block: 'nearest', behavior: 'smooth' });
        }, 0);
      }
      return colsNode;
    };

    const renderTestsTab = () => {
      const colTh = (e, isNum = false) => {
        const full = `${e.meta.group.label} · ${traceTrialLabel(e.meta.group, e.meta.trial)}`;
        return h('th', { class: isNum ? 'num' : null, title: full },
          h('span', { class: 'tc-th-col' },
            h('i', { class: 'dot round', style: `background:${e.meta.color}` }),
            h('span', { class: 'tc-th-name', text: e.meta.group.label }),
            h('span', { class: 'mono muted', text: traceTrialLabel(e.meta.group, e.meta.trial) })));
      };
      const testNames = [...new Set(selectedEntries.flatMap((e) => (e.detail?.tests?.tests || []).map((x) => x.name)))];
      const testStatusOf = (entry, name) => (entry.detail?.tests?.tests || []).find((x) => x.name === name) || null;
      const orderedTests = [...testNames].sort((a, b) => {
        const diff = (name) => new Set(selectedEntries.map((e) => testStatusOf(e, name)?.status || 'none')).size > 1 ? 0 : 1;
        return diff(a) - diff(b) || a.localeCompare(b);
      });
      const testsTable = orderedTests.length ? h('div', { class: 'table-scroll' }, h('table', {},
        h('thead', {}, h('tr', {},
          h('th', { text: 'Verifier 测试用例' }),
          ...selectedEntries.map((e) => colTh(e, false)))),
        h('tbody', {}, orderedTests.map((name) => {
          const statuses = selectedEntries.map((e) => testStatusOf(e, name));
          const changed = new Set(statuses.map((s) => s?.status || 'none')).size > 1;
          return h('tr', { class: changed ? 'diff' : null },
            h('td', { class: 'mono', title: name, text: name.split('::').pop() }),
            ...statuses.map((st) => h('td', {}, st
              ? badge(st.status === 'passed' ? 'pass' : st.status === 'failed' ? 'fail' : 'invalid', st.message)
              : dash())));
        })))) : h('div', { class: 'empty', text: '所选 Trial 没有逐条判分测试报告' });

      const behaviors = selectedEntries.map((e) => trialBehavior(e.meta.trial));
      const behaviorRows = [
        ['读 / 查步数', (b) => b.counts.read || 0],
        ['编辑 / 改写步数', (b) => b.edit_steps ?? b.counts.edit ?? 0],
        ['测试 / 验证步数', (b) => b.test_steps ?? b.counts.test ?? 0],
        ['执行 / 环境步数', (b) => b.counts.exec || 0],
        ['规划 / 子代理步数', (b) => b.counts.plan || 0],
        ['报错步数', (b) => b.error_steps || 0, true],
        ['重复工具调用', (b) => b.redundant_calls || 0, true],
        ['首次改写步骤', (b) => b.first_edit_step != null ? `#${b.first_edit_step}` : null],
        ['首次测试步骤', (b) => b.first_test_step != null ? `#${b.first_test_step}` : null],
      ];
      const behaviorTable = h('div', { class: 'table-scroll' }, h('table', {},
        h('thead', {}, h('tr', {},
          h('th', { text: '统一行为指标' }),
          ...selectedEntries.map((e) => colTh(e, true)))),
        h('tbody', {}, behaviorRows.map(([label, getter, isWarn]) => h('tr', {},
          h('td', { text: label }),
          ...behaviors.map((b) => {
            if (!b) return h('td', { class: 'num muted', text: '不可用' });
            const v = getter(b);
            if (v === null || v === undefined || v === 0) return h('td', { class: 'num mono' }, dash());
            return h('td', { class: 'num mono' + (isWarn ? ' flag' : ''), text: String(v) });
          }))))));

      const editedFilesUnion = [...new Set(behaviors.flatMap((b) => b?.edited_files || []))].sort();
      const filesTable = editedFilesUnion.length ? h('div', { class: 'table-scroll' }, h('table', {},
        h('thead', {}, h('tr', {},
          h('th', { text: '改写文件' }),
          ...selectedEntries.map((e) => colTh(e, true)))),
        h('tbody', {}, editedFilesUnion.map((file) => {
          const flags = behaviors.map((b) => (b ? (b.edited_files || []).includes(file) : null));
          const knownFlags = flags.filter((f) => f !== null);
          const changed = new Set(knownFlags).size > 1;
          return h('tr', { class: changed ? 'diff' : null },
            h('td', { class: 'mono', text: file }),
            ...flags.map((hit) => hit === null
              ? h('td', { class: 'num muted', text: '不可用' })
              : h('td', { class: 'num' }, hit ? h('span', { class: 'tag pos', text: '已改' }) : dash())));
        })))) : h('div', { class: 'empty', text: '所选 Trial 没有识别到明确的文件改写' });

      const toolNames = [...new Set(selectedEntries.flatMap((e) => (e.detail?.tools || []).map(([n]) => n)))].sort();
      const toolCount = (entry, name) => (entry.detail?.tools || []).find(([n]) => n === name)?.[1] || 0;
      const toolErr = (entry, name) => (entry.detail?.tool_timing || []).find((x) => x.name === name)?.errors || 0;
      const toolsTable = toolNames.length ? h('div', { class: 'table-scroll' }, h('table', {},
        h('thead', {}, h('tr', {},
          h('th', { text: '原始工具名' }),
          ...selectedEntries.map((e) => colTh(e, true)))),
        h('tbody', {}, toolNames.map((name) => h('tr', {},
          h('td', {}, h('span', { class: 'tool-name', text: name })),
          ...selectedEntries.map((e) => {
            const cnt = toolCount(e, name);
            const errs = toolErr(e, name);
            return h('td', { class: 'num mono' }, cnt ? String(cnt) : dash(), errs ? h('span', { class: 'sub flag', text: `${errs} 错` }) : null);
          })))))) : h('div', { class: 'empty', text: '所选 Trial 没有工具调用记录' });

      return h('div', { class: 'tc-aux-grid' },
        panel('跨 Harness 行为结构对比', '按统一动作语义归一化', behaviorTable),
        panel('涉及文件改动对照', `${editedFilesUnion.length} 个文件 · 差异行高亮`, filesTable),
        panel('判分单测逐项对照', '结果不同的用例置顶', testsTable),
        panel('原始工具调用分布', `${toolNames.length} 种工具`, toolsTable));
    };

    const renderCtxTab = () => {
      const ctxItems = selectedEntries.map((e) => {
        const r = e.detail?.row || e.meta.trial;
        const c = r.initial_composition;
        const reqs = e.detail?.requests || [];
        return h('div', { class: 'tc-ctx-item' },
          h('div', { class: 'tc-ctx-hd' },
            h('b', { class: 'mono', text: `${e.meta.group.label} · ${traceTrialLabel(e.meta.group, e.meta.trial)}` }),
            h('span', { class: 'mono muted', text: `初始 ${compact(r.initial_input_tokens)} · 总计 ${compact(r.total_tokens)} · 缓存 ${pct(r.cache_ratio)}` })),
          c ? [stackBar(compositionSegments(c)),
            keys(PARTS.map(([k, l]) => ['c-' + k, `${l} ${compact(c[k])}`]))]
            : h('span', { class: 'muted', text: '未采集初始上下文组成' }),
          reqs.length ? columns(reqs.map((req) => ({
            title: `请求 #${req.seq} · 输入 ${int(req.input_tokens)} · 输出 ${int(req.output_tokens)}`,
            segments: [['t-cached', req.cache_tokens || 0], ['t-input', Math.max(0, (req.input_tokens || 0) - (req.cache_tokens || 0))], ['t-output', req.output_tokens || 0]],
          })), true) : null);
      });

      const timeItems = selectedEntries.map((e) => {
        const r = e.detail?.row || e.meta.trial;
        const split = e.detail?.time_split || {};
        const segs = [['t-model', split.model_s || 0, '等待模型'], ['t-tool', split.tool_s || 0, '执行工具'], ['t-other', split.other_s || 0, '其他']];
        const hasSplit = split.model_s !== null && split.model_s !== undefined || split.tool_s !== null && split.tool_s !== undefined;
        return h('div', { class: 'tc-ctx-item' },
          h('div', { class: 'tc-ctx-hd' },
            h('b', { class: 'mono', text: `${e.meta.group.label} · ${traceTrialLabel(e.meta.group, e.meta.trial)}` }),
            h('span', { class: 'mono muted', text: `总用时 ${dur(r.lifecycle ? r.lifecycle.total_s : r.elapsed_s)} · TPS ${tps(r.tps)} · TTFT ${ttft(r.ttft_ms)}` })),
          hasSplit ? [stackBar(segs), keys(segs.map(([cls, v, l]) => [cls, `${l} ${dur(v)}`]))]
            : stackBar(timeParts(r)));
      });

      return h('div', { class: 'tc-aux-grid' },
        panel('初始上下文与逐请求 Token', '缓存 / 未缓存输入 / 输出', h('div', { class: 'tc-ctx-list' }, ...ctxItems)),
        panel('耗时拆解', '模型等待 / 工具执行 / 其他', h('div', { class: 'tc-ctx-list' }, ...timeItems)));
    };

    const subTabs = h('div', { class: 'tc-subtabs' },
      h('div', { class: 'tc-tabs', role: 'tablist' },
        [['steps', '轨迹并排对照'], ['tests', '单测 & 工具分布'], ['ctx', '上下文 & 耗时拆解']].map(([id, label]) =>
          h('button', {
            type: 'button',
            class: 'tc-tab',
            'aria-pressed': String(viewState.subTab === id),
            onclick: () => { viewState.subTab = id; redraw(); },
          }, label))),
      viewState.subTab === 'steps' ? h('div', { class: 'tc-bar-right' },
        h('button', {
          type: 'button',
          class: 'button sm' + (viewState.syncStep ? ' accent' : ''),
          onclick: () => { viewState.syncStep = !viewState.syncStep; redraw(); },
        }, '按 Step 同步高亮：' + (viewState.syncStep ? '开' : '关')),
        h('button', {
          type: 'button',
          class: 'button sm' + (viewState.errOnly ? ' accent' : ''),
          onclick: () => { viewState.errOnly = !viewState.errOnly; redraw(); },
        }, '仅看报错/分叉步'),
        h('button', {
          type: 'button',
          class: 'button sm' + (viewState.expandOutputs ? ' accent' : ''),
          onclick: () => { viewState.expandOutputs = !viewState.expandOutputs; redraw(); },
        }, viewState.expandOutputs ? '收起长输出' : '展开全部输出')) : null);

    const detailPanel = h('section', { class: 'tc-panel' },
      subTabs,
      viewState.subTab === 'steps' ? renderStepsTab() : viewState.subTab === 'tests' ? renderTestsTab() : renderCtxTab());

    return h('div', { class: 'tc-shell' }, topBar, swimlanePanel, detailPanel);
  });
}

async function renderBatch(id) {
  navCurrent('overview');
  const batch = await api('/api/batch?id=' + encodeURIComponent(id));
  state.live = !batch.finished;
  $('#title').textContent = '多 harness 评测';
  crumbs([{ text: 'Profiles', href: '#/' }, { text: '多 harness 评测' }]);
  const nameOf = (p) => p.name || p.default_name || p.id;
  const profiles = panel('本批 Profile', `${batch.profiles.length} 个 harness · 同一组题和模型`, h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, ['Profile', 'Harness / 版本', '状态'].map((t) => h('th', { text: t })))),
    h('tbody', {}, batch.profiles.map((p) => h('tr', {},
      h('td', {}, link(profileHref(p), nameOf(p))),
      h('td', { class: 'mono', text: p.harness ? p.harness.label : p.profile_version_label || '—' }),
      h('td', { text: PROFILE_STATUS[p.status] || p.status })))))));
  const byId = new Map(batch.profiles.map((p) => [p.id, p]));
  const rows = batch.groups.map((g) => {
    const runs = g.runs.filter((r) => r.run);
    const done = g.runs.every((r) => !['pending', 'running'].includes(r.status));
    const compare = runs.length >= 2
      ? h('a', { class: 'button sm accent', href: '#/compare/' + runs.map((r) => encodeURIComponent(r.run)).join(','),
        text: `逐题对比（${runs.length} 个 harness）→` })
      : h('span', { class: 'muted', text: '至少两个 harness 开始运行后可对比' });
    return h('tr', {},
      h('td', { text: g.suite_name || g.suite }),
      h('td', { class: 'mono', text: g.model || '—' }),
      h('td', {}, g.runs.map((r) => h('div', {}, h('span', { class: 'muted', text: nameOf(byId.get(r.profile) || { id: r.profile }) + ' ' }),
        r.runs.length ? link('#/job/' + encodeURIComponent(r.runs[r.runs.length - 1]), (ITEM_STATUS[r.status] || r.status) + (r.runs.length > 1 ? `（${r.runs.length} 次运行）` : ''))
          : h('span', { text: ITEM_STATUS[r.status] || r.status })))),
      h('td', {}, done ? null : h('span', { class: 'tag warn', text: '运行中' }), ' ', compare));
  });
  const groups = panel('逐题对比', '每个评测集和模型一组；对比页每道题都能打开轨迹对比', h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, ['评测集', '模型', '各 harness 的作业', '对比'].map((t) => h('th', { text: t })))),
    h('tbody', {}, rows))));
  return h('div', {}, profiles, groups);
}

// ------------------------------------------------------------ compare
const VALID_STATUSES = ['pass', 'partial', 'fail', 'timeout'];
function jobTitle(j) { return j.profile_name || j.model || j.name; }
function jobSub(j) {
  return [j.profile_version_label, j.profile_features?.length ? j.profile_features.join(', ') : null,
    j.profile_name ? j.model : null, j.name].filter(Boolean).join(' · ');
}
function deltaPct(curr, base) {
  if (curr === null || curr === undefined || base === null || base === undefined) return '';
  const d = (curr - base) * 100;
  return (d > 0 ? '+' : '') + d.toFixed(1) + '%';
}
function deltaRel(curr, base) {
  if (curr === null || curr === undefined || base === null || base === undefined || base <= 0) return null;
  const d = (curr - base) / base * 100;
  return { value: d, text: (d > 0 ? '+' : '') + Math.round(d) + '%' };
}
function compareCsv(jobs, tasks, byJob, titleOf = jobTitle) {
  const esc = (v) => `"${String(v ?? '').replace(/"/g, '""')}"`;
  const head = ['task', ...jobs.flatMap((j) => [
    `${titleOf(j)} status`, `${titleOf(j)} tokens`, `${titleOf(j)} elapsed_s`,
    `${titleOf(j)} turns`, `${titleOf(j)} tool_calls`, `${titleOf(j)} tool_success_rate`,
    `${titleOf(j)} redundant_tool_call_rate`, `${titleOf(j)} tps`, `${titleOf(j)} ttft_ms`,
  ])];
  const lines = [head.map(esc).join(',')];
  for (const task of tasks) {
    lines.push([task, ...byJob.flatMap((m) => {
      const r = m.get(task);
      return r ? [
        r.status, r.total_tokens ?? '', r.elapsed_s ?? '',
        r.turns ?? '', r.tool_calls ?? '', r.tool_success_rate ?? '',
        r.redundant_tool_call_rate ?? '', r.tps ?? '', r.ttft_ms ?? '',
      ] : ['', '', '', '', '', '', '', '', ''];
    })].map(esc).join(','));
  }
  return lines.join('\n') + '\n';
}

async function renderCompare(names, profileId) {
  navCurrent('overview');
  const uniqueNames = [...new Set(names.filter(Boolean))];
  if (uniqueNames.length < 2) {
    $('#title').textContent = profileId ? '作业对比台' : '多版本对比台';
    crumbs([
      { text: 'Profiles', href: '#/' },
      ...(profileId ? [
        { text: 'Profile 聚合', href: profileHref({ id: profileId }) },
        { text: '作业与逐任务', href: profileJobsHref({ id: profileId }) },
      ] : []),
      { text: profileId ? '作业对比' : '多版本对比' },
    ]);
    state.live = false;
    return panel('对比', null, h('div', { class: 'empty', text: '从首页或榜单勾选 2 个以上 Profile，或从 Profile 作业页进入作业对比。' }));
  }
  const loaded = await Promise.all(uniqueNames.map((n) => api(withPrice('/api/job?name=' + encodeURIComponent(n)))));
  state.live = loaded.some((j) => j.running);
  const sameProfile = Boolean(loaded[0].profile && loaded.every((j) => j.profile === loaded[0].profile));
  const targetProfileId = profileId || (sameProfile ? loaded[0].profile : null);
  const profileObj = targetProfileId ? await api('/api/profile?id=' + encodeURIComponent(targetProfileId)).catch(() => null) : null;
  const canOverride = Boolean(sameProfile && profileObj?.can_run);
  $('#title').textContent = sameProfile ? '作业对比台' : '多版本对比台';
  crumbs([
    { text: 'Profiles', href: '#/' },
    ...(targetProfileId ? [
      { text: profileObj ? profileName(profileObj) : (loaded[0].profile_name || 'Profile'), href: profileHref({ id: targetProfileId }) },
      { text: '作业与逐任务', href: profileJobsHref({ id: targetProfileId }) },
    ] : []),
    { text: sameProfile ? '作业对比' : '多版本对比' },
  ]);
  const prefix = profileId ? profileHref({ id: profileId }) + '/compare/' : '#/compare/';
  return localView((redraw) => {
    const baseName = uniqueNames.includes(state.compareBaseline) ? state.compareBaseline : uniqueNames[0];
    state.compareBaseline = baseName;
    const jobs = [loaded.find((j) => j.name === baseName), ...loaded.filter((j) => j.name !== baseName)];
    const labelCounts = new Map();
    for (const j of jobs) if (j.submission_label) labelCounts.set(j.submission_label, (labelCounts.get(j.submission_label) || 0) + 1);
    const titleOf = (j) => {
      if (!sameProfile) return jobTitle(j);
      if (!j.submission_label) return j.name;
      return labelCounts.get(j.submission_label) > 1 ? `${j.submission_label} · ${j.name.slice(-8)}` : j.submission_label;
    };
    const subOf = (j) => (sameProfile ? [j.model, j.name].filter(Boolean).join(' · ') : [j.submission_label, jobSub(j)].filter(Boolean).join(' · '));
    const colors = jobs.map((_, i) => profileColor(i));
    const byJob = jobs.map((j) => {
      const m = new Map();
      for (const r of j.rows) if (r.first_attempt) m.set(r.task, r);
      return m;
    });
    const attemptsByJob = jobs.map((j) => {
      const m = new Map();
      for (const r of j.rows) {
        if (!m.has(r.task)) m.set(r.task, []);
        m.get(r.task).push(r);
      }
      for (const list of m.values()) list.sort((a, b) => (a.attempt_number || 0) - (b.attempt_number || 0));
      return m;
    });
    const tasks = [...new Set(jobs.flatMap((j) => j.rows.map((r) => r.task)))].sort();
    const common = tasks.filter((t) => byJob.every((m) => m.has(t) && VALID_STATUSES.includes(m.get(t).status)));
    const suiteName = [...new Set(jobs.map((j) => j.suite_name || j.dataset).filter(Boolean))].join(' / ');

    const chips = jobs.map((j, i) => {
      const isBase = i === 0;
      const removeBtn = jobs.length > 2 ? h('button', { type: 'button', title: '移出对比', 'aria-label': '移出 ' + titleOf(j),
        onclick: () => {
          const rest = jobs.filter((x) => x.name !== j.name).map((x) => x.name);
          location.hash = prefix + rest.map(encodeURIComponent).join(',');
        } }, '×') : null;
      const pinBtn = !isBase ? h('button', { type: 'button', title: '设为基准',
        onclick: () => { state.compareBaseline = j.name; redraw(); } }, '设为基准') : null;
      return h('span', { class: 'ver-chip', style: `border-color:${colors[i]}88` },
        h('span', { style: `color:${colors[i]}`, text: '★' }),
        h('strong', { class: 'mono', text: titleOf(j) }),
        j.authoritative ? h('span', { class: 'tag pos', text: '权威' }) : null,
        isBase ? h('span', { class: 'tag warn', text: '基准' }) : pinBtn,
        removeBtn);
    });
    const exportBtn = h('button', { type: 'button', class: 'button sm', onclick: () => {
      const blob = new Blob([compareCsv(jobs, tasks, byJob, titleOf)], { type: 'text/csv;charset=utf-8' });
      const url = URL.createObjectURL(blob);
      const a = h('a', { href: url, download: 'bench-compare.csv' });
      a.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
    } }, '导出对比 CSV');
    const modelsAcrossJobs = new Set(jobs.map((j) => j.model).filter(Boolean));
    const ctrlBar = h('div', { class: 'cmp-ctrl' },
      h('div', { class: 'cmp-chips' }, h('span', { class: 'muted', style: 'font-size:12px', text: '对比对象：' }), ...chips),
      h('div', { style: 'display:flex;gap:8px;align-items:center;flex-wrap:wrap' },
        h('span', { class: 'tag', text: '价格：' + (jobs[0]?.pricing?.label || PRICE_LABELS[state.priceSchedule]) }),
        modelsAcrossJobs.size > 1 ? h('span', { class: 'tag warn', text: `含 ${modelsAcrossJobs.size} 个不同模型` }) : null,
        suiteName ? h('span', { class: 'tag', text: '评测集：' + suiteName }) : null, exportBtn));

    const points = jobs.map((j) => commonCostPass(j, common));
    const commonRates = jobs.map((_, i) => common.length ? common.filter((t) => byJob[i].get(t).status === 'pass').length / common.length : null);
    const commonPassed = tasks.filter((t) => byJob.every((m) => {
      const r = m.get(t);
      return r && r.status === 'pass' && r.turns !== null && r.turns !== undefined;
    }));
    const commonTurns = jobs.map((_, i) => commonPassed.length
      ? commonPassed.reduce((sum, t) => sum + byJob[i].get(t).turns, 0) / commonPassed.length
      : null);
    const baseCommonTurns = commonTurns[0];
    const baseRate = commonRates[0];
    const baseCommonCost = points[0]?.cost;
    const baseSummary = jobs[0].summary || {};
    const commonKs = stabilityKeys(baseSummary).filter((k) => jobs.every((j) => j.summary?.pass_at_k?.[k] != null));
    const fullCommonKs = commonKs.filter((k) => jobs.every((j) => {
      const target = j.summary?.multi_attempt_tasks || 0;
      return target > 0 && j.summary?.stability_coverage?.[k] === target;
    }));
    const compareK = fullCommonKs.length ? fullCommonKs[fullCommonKs.length - 1] : (commonKs.length ? commonKs[commonKs.length - 1] : null);
    const summaryRows = jobs.map((j, i) => {
      const s = j.summary;
      const isBase = i === 0;
      const point = points[i];
      const frontier = point && !points.some((other) => other && dominated(point, other));
      let wins = 0; let losses = 0;
      if (!isBase) {
        for (const t of common) {
          const bPass = byJob[0].get(t).status === 'pass';
          const cPass = byJob[i].get(t).status === 'pass';
          if (!bPass && cPass) wins += 1;
          else if (bPass && !cPass) losses += 1;
        }
      }
      const rDelta = !isBase ? deltaPct(commonRates[i], baseRate) : '';
      const cDelta = !isBase ? deltaRel(point?.cost, baseCommonCost) : null;
      const stepDelta = !isBase ? deltaRel(commonTurns[i], baseCommonTurns) : null;
      const passAtInfo = stabilityValues(s, 'pass_at_k');
      const passPowInfo = stabilityValues(s, 'pass_pow_k');
      const stabK = compareK || passAtInfo.primary;
      const passAtVal = stabK ? s.pass_at_k?.[stabK] : null;
      const passPowVal = stabK ? s.pass_pow_k?.[stabK] : null;
      const passAtDelta = !isBase && compareK ? deltaPct(passAtVal, baseSummary.pass_at_k?.[compareK]) : '';
      const passPowDelta = !isBase && compareK ? deltaPct(passPowVal, baseSummary.pass_pow_k?.[compareK]) : '';
      const meanTok = s.token_trials ? s.total_tokens / s.token_trials : null;
      const roleTag = isBase ? h('span', { class: 'tag warn', style: 'margin-right:6px', text: '基准' })
        : h('button', { type: 'button', class: 'tag acc', style: 'margin-right:6px;cursor:pointer', title: '点击设为基准',
          onclick: () => { state.compareBaseline = j.name; redraw(); } }, i === jobs.length - 1 ? '候选' : `版本 ${i + 1}`);
      const authAction = canOverride && j.suite && !j.running
        ? h('td', { class: 'num' }, h('button', {
          type: 'button',
          class: j.authoritative ? 'button sm' : 'button sm accent',
          onclick: (e) => setAuthoritative(j.profile, j.suite, 'profile_item_model' in j ? j.profile_item_model : j.model, j.authoritative ? null : j.name, e.currentTarget),
        }, j.authoritative ? '取消权威' : '设为权威'))
        : (canOverride ? h('td', { class: 'num' }, dash()) : null);
      return h('tr', { class: !isBase && i === jobs.length - 1 ? 'ours' : null },
        h('td', {}, roleTag, h('strong', { class: 'mono', text: titleOf(j) }),
          j.authoritative ? h('span', { class: 'tag pos', style: 'margin-left:6px', text: '权威' }) : null,
          h('span', { class: 'sub mono', text: subOf(j) })),
        h('td', { class: 'num mono' + (rDelta.startsWith('+') ? ' pos' : rDelta.startsWith('-') ? ' neg' : '') },
          pct(commonRates[i], 1), rDelta ? ` (${rDelta})` : ''),
        h('td', { class: 'num mono' }, isBase ? h('span', { class: 'faint', text: '基准' })
          : common.length ? h('span', {}, h('span', { class: 'pos', text: '+' + wins }), ' / ', h('span', { class: 'neg', text: '-' + losses })) : dash()),
        h('td', { class: 'num mono' + (cDelta ? (cDelta.value < 0 ? ' pos' : cDelta.value > 0 ? ' neg' : '') : '') },
          point ? usd(point.cost) : dash(), cDelta ? ` (${cDelta.text})` : '',
          point ? h('span', { class: 'sub mono', text: `均通过 ${pct(point.pass, 1)}` }) : null),
        h('td', {}, frontier ? h('span', { class: 'tag pos', text: '★ 前沿' }) : point ? '' : dash()),
        h('td', { class: 'num mono' }, usd(s.cost_per_task),
          h('span', { class: 'sub mono', text: `通过 ${usd(s.cost_per_pass)}` })),
        h('td', { class: 'num mono' }, stabK
          ? h('span', {}, `p@${stabK} ${pct(passAtVal)}`, passAtDelta ? ` (${passAtDelta})` : '',
            h('span', { class: 'sub mono', text: `p^${stabK} ${pct(passPowVal)}${passPowDelta ? ' (' + passPowDelta + ')' : ''}` }))
          : h('span', { class: 'faint', text: '需多次尝试' })),
        h('td', { class: 'num mono' + (stepDelta ? (stepDelta.value < 0 ? ' pos' : stepDelta.value > 0 ? ' neg' : '') : '') },
          commonTurns[i] != null ? `${fixed(commonTurns[i])} 轮` : dash(),
          isBase && commonTurns[i] != null ? ' (基准)' : stepDelta ? ` (${stepDelta.text})` : '',
          commonPassed.length ? h('span', { class: 'sub mono', text: `共同通过 ${commonPassed.length} 题` }) : null),
        h('td', { class: 'num mono' }, s.tool_exec_total > 0 ? pct(s.tool_success_rate) : dash(),
          (s.trajectory_tool_calls || 0) > 0 ? h('span', { class: 'sub mono', text: `重复 ${pct(s.redundant_tool_call_rate)}` }) : null),
        h('td', { class: 'num mono', text: `${s.tasks_solved || 0} / ${s.tasks_attempted || 0}` }),
        h('td', { class: 'num mono' }, compact(meanTok),
          h('span', { class: 'sub mono', text: `缓存 ${pct(s.cache_hit_rate)}` })),
        authAction);
    });
    const summaryHeads = [
      sameProfile ? '作业' : 'Profile 版本', '共同题首次满分', '较基准胜负', '共同题成本', '前沿', '每题 / 通过成本',
      'pass@k / pass^k', 'Step Overhead', '工具成功 / 重复率', '至少通过', '总 Token / 缓存',
      ...(canOverride ? ['权威覆盖'] : []),
    ];
    const summaryPanel = panel(sameProfile ? 'Agent / Harness 作业总览矩阵' : 'Agent / Harness 多版本总览矩阵',
      `共同首次有效 ${common.length} / ${tasks.length} 题 · 共同通过 ${commonPassed.length} 题用于 Step Overhead · 点击标签可切换基准` + (canOverride ? ' · 可直接指定权威结果' : ''),
      h('div', { class: 'table-scroll' }, h('table', {},
        h('thead', {}, h('tr', {}, summaryHeads.map((t, i) => h('th', { class: i > 0 && i !== 4 ? 'num' : null, text: t })))),
        h('tbody', {}, summaryRows))));

    const baseTps = baseSummary.tps;
    const baseTtft = baseSummary.ttft_ms;
    let providerDrift = false;
    const providerRows = jobs.map((j, i) => {
      const s = j.summary || {};
      const isBase = i === 0;
      const tpsDelta = !isBase ? deltaRel(s.tps, baseTps) : null;
      const ttftDelta = !isBase ? deltaRel(s.ttft_ms, baseTtft) : null;
      if ((ttftDelta && Math.abs(ttftDelta.value) >= 50) || (s.request_service_error_rate || 0) >= 0.05 || (s.provider_invalid_trials || 0) > 0) providerDrift = true;
      return h('tr', {},
        h('td', {}, h('span', { class: isBase ? 'tag warn' : 'tag', style: 'margin-right:6px', text: isBase ? '基准' : (i === jobs.length - 1 ? '候选' : `版本 ${i + 1}`) }),
          h('strong', { class: 'mono', text: titleOf(j) }),
          h('span', { class: 'sub mono', text: j.model || '—' })),
        h('td', { class: 'num mono' + (tpsDelta ? (tpsDelta.value > 0 ? ' pos' : tpsDelta.value < 0 ? ' neg' : '') : '') },
          tps(s.tps), tpsDelta ? ` (${tpsDelta.text})` : '',
          h('span', { class: 'sub mono', text: `${s.profiled_requests || 0}/${s.requests || 0} 请求` })),
        h('td', { class: 'num mono' + (ttftDelta ? (ttftDelta.value < 0 ? ' pos' : ttftDelta.value > 0 ? ' neg' : '') : '') },
          ttft(s.ttft_ms), ttftDelta ? ` (${ttftDelta.text})` : '',
          h('span', { class: 'sub mono', text: `P50 ${ttft(s.ttft_p50_ms)} · P95 ${ttft(s.ttft_p95_ms)}` })),
        h('td', { class: 'num mono', text: s.request_duration_ms == null ? '未采集' : msf(s.request_duration_ms) }),
        h('td', { class: 'num mono' + ((s.request_service_error_rate || 0) > 0 ? ' warn' : '') },
          s.request_service_error_rate != null ? pct(s.request_service_error_rate, 1) : '未采集',
          s.request_service_error_rate != null ? h('span', { class: 'sub mono', text: `429:${int(s.request_http_429 || 0)} · 5xx:${int(s.request_http_5xx || 0)} · 中断:${int(s.request_incomplete || 0)}` }) : null),
        h('td', { class: 'num mono' + ((s.provider_invalid_trials || 0) > 0 ? ' warn' : '') },
          int(s.provider_invalid_trials || 0),
          h('span', { class: 'sub mono', text: `总无效 ${int(s.counts?.invalid || 0)}` })));
    });
    const providerPanel = panel('Provider / 模型服务基线对比',
      '用于排除推理速度、TTFT 抖动或服务端限流/中断对 Agent 对比结论的干扰',
      h('div', {},
        providerDrift ? h('div', { class: 'cmp-provider-note', text: '注意：对比作业之间存在较明显的 Provider 服务延迟波动、服务错误或 Provider 侧无效，解读 Agent 差异时请先核对本表。' }) : null,
        h('div', { class: 'table-scroll' }, h('table', {},
          h('thead', {}, h('tr', {},
            ['作业 / 模型', 'TPS（生成）', 'TTFT（均值 / P50 / P95）', '单请求平均耗时', '服务错误 / 中断率', 'Provider 侧无效数'].map((t, i) =>
              h('th', { class: i > 0 ? 'num' : null, text: t })))),
          h('tbody', {}, providerRows)))));

    const candIdx = jobs.length - 1;
    const classified = tasks.map((task) => {
      const rows = byJob.map((m) => m.get(task) || null);
      const b = rows[0]; const c = rows[candIdx];
      const bValid = b && VALID_STATUSES.includes(b.status);
      const cValid = c && VALID_STATUSES.includes(c.status);
      const statuses = rows.map((r) => r?.status).filter(Boolean);
      const changed = new Set(statuses).size > 1 || rows.some((r) => !r);
      let kind = 'same_fail';
      if (!bValid || !cValid) kind = c && c.status === 'pass' && b && b.status === 'invalid' ? 'fixed_invalid' : 'invalid';
      else if (b.status !== 'pass' && c.status === 'pass') kind = 'gain';
      else if (b.status === 'pass' && c.status !== 'pass') kind = 'regress';
      else if (b.status === 'pass' && c.status === 'pass') kind = 'same_pass';
      const tokDelta = deltaRel(c?.total_tokens, b?.total_tokens);
      return { task, rows, kind, changed, tokDelta };
    });
    const flowCounts = {
      gain: classified.filter((x) => x.kind === 'gain').length,
      same_pass: classified.filter((x) => x.kind === 'same_pass').length,
      regress: classified.filter((x) => x.kind === 'regress').length,
      same_fail: classified.filter((x) => x.kind === 'same_fail').length,
      invalid: classified.filter((x) => x.kind === 'invalid' || x.kind === 'fixed_invalid').length,
    };
    const flowBar = tasks.length ? h('section', { class: 'flow-strip' },
      h('div', { class: 'flow-head' },
        h('strong', { text: `${tasks.length} 道题演进分布（${titleOf(jobs[candIdx])} vs ${titleOf(jobs[0])}）` }),
        h('span', { class: 'mono' },
          h('span', { class: 'pos', text: `突破通过 ${flowCounts.gain}` }), ' · ',
          h('span', { class: 'muted', text: `持续通过 ${flowCounts.same_pass}` }), ' · ',
          h('span', { class: 'neg', text: `退步 ${flowCounts.regress}` }), ' · ',
          h('span', { class: 'faint', text: `持续失败 ${flowCounts.same_fail}` }), ' · ',
          h('span', { class: 'warn', text: `无效/单侧 ${flowCounts.invalid}` }))),
      h('div', { class: 'outcome-bar big' },
        flowCounts.gain ? h('span', { class: 'seg s-pass', width: (100 * flowCounts.gain / tasks.length) + '%' }) : null,
        flowCounts.same_pass ? h('span', { class: 'seg', style: `width:${100 * flowCounts.same_pass / tasks.length}%;background:#3a5c52` }) : null,
        flowCounts.regress ? h('span', { class: 'seg s-fail', width: (100 * flowCounts.regress / tasks.length) + '%' }) : null,
        flowCounts.same_fail ? h('span', { class: 'seg', style: `width:${100 * flowCounts.same_fail / tasks.length}%;background:#393840` }) : null,
        flowCounts.invalid ? h('span', { class: 'seg s-invalid', width: (100 * flowCounts.invalid / tasks.length) + '%' }) : null)) : null;

    const filterMeta = [
      ['all', '全部', classified.length],
      ['diff', '仅看变化', classified.filter((x) => x.changed).length],
      ['gain', '突破通过', flowCounts.gain],
      ['regress', '退步', flowCounts.regress],
      ['fail', '持续失败', flowCounts.same_fail],
      ['invalid', '无效/单侧', flowCounts.invalid],
    ];
    const filterChips = h('div', { class: 'chips', style: 'padding:0' }, filterMeta.map(([key, label, cnt]) =>
      h('button', { type: 'button', class: 'chip', 'aria-pressed': String(state.compareFilter === key),
        onclick: () => { state.compareFilter = key; redraw(); } }, label, ' ', h('span', { class: 'mono faint', text: String(cnt) }))));
    const search = h('input', { type: 'search', placeholder: '搜索任务', value: state.compareSearch, 'aria-label': '搜索对比任务',
      onfocus: () => { state.editing = true; }, onblur: () => { state.editing = false; },
      oninput: (e) => { state.compareSearch = e.target.value; drawMatrix(); } });
    const tbody = h('tbody', {});

    const TREND_INFO = {
      gain: ['gain', '↗ 突破通过'],
      regress: ['regress', '↘ 出现退步'],
      same_pass: ['same', '→ 持续通过'],
      same_fail: ['same', '→ 持续失败'],
      fixed_invalid: ['warn', '↺ 修复无效'],
      invalid: ['warn', '无效 / 单侧'],
    };

    function drawMatrix() {
      const q = (state.compareSearch || '').trim().toLowerCase();
      const visible = classified.filter((x) => {
        if (state.compareFilter === 'diff' && !x.changed) return false;
        if (state.compareFilter === 'gain' && x.kind !== 'gain') return false;
        if (state.compareFilter === 'regress' && x.kind !== 'regress') return false;
        if (state.compareFilter === 'fail' && x.kind !== 'same_fail') return false;
        if (state.compareFilter === 'invalid' && x.kind !== 'invalid' && x.kind !== 'fixed_invalid') return false;
        return !q || x.task.toLowerCase().includes(q);
      });
      tbody.replaceChildren(...(visible.length ? visible.map((x) => {
        const [cls, label] = TREND_INFO[x.kind];
        const rowCls = x.kind === 'gain' ? 'gain' : x.kind === 'regress' ? 'regress' : x.changed ? 'diff' : null;
        const allJobNames = [...new Set(x.rows.map((r, i) => r?.job || jobs[i].name).filter(Boolean))];
        const rowSuites = [...new Set(x.rows.map((r, i) => r ? jobs[i].suite : null).filter(Boolean))];
        const sharedSuite = rowSuites.length === 1 ? rowSuites[0] : null;
        return h('tr', { class: rowCls },
          h('td', { class: 'mono' }, h('div', { class: 'cmp3-task-cell' },
            h('span', { text: x.task }),
            h('a', { class: 'cmp3-trace', href: taskTraceHref(x.task, { jobs: allJobNames, suite: sharedSuite }), text: '多维轨迹对比 →' }))),
          ...x.rows.map((r, i) => {
            if (!r) return h('td', {}, dash());
            const attempts = attemptsByJob[i].get(x.task) || [r];
            const info = [r.tests ? `${r.tests.passed}/${r.tests.total}` : null, compact(r.total_tokens), dur(r.elapsed_s)].filter(Boolean).join(' · ');
            const attStrip = attempts.length > 1 ? h('div', { class: 'cmp3-attempts' },
              h('span', { class: 'attempt-strip' }, attempts.map((a) => h('a', {
                href: taskTraceHref(x.task, { job: a.job || jobs[i].name, trial: a.trial, suite: jobs[i].suite, mode: 'intra' }),
                title: `第 ${a.attempt_number || 1} 次 · ${STATUS[a.status] || a.status}（点击对比同 Harness 多次尝试）`,
              }, h('i', { class: 'attempt-sq s-' + a.status })))),
              h('a', { class: 'cmp3-trace', href: taskTraceHref(x.task, { job: r.job || jobs[i].name, suite: jobs[i].suite, mode: 'intra' }), text: `同组 ${attempts.length} 次` })) : null;
            const trace = i > 0 && x.rows[0] ? h('a', { class: 'cmp3-trace', href: traceHref({ job: x.rows[0].job || jobs[0].name, trial: x.rows[0].trial }, { job: r.job || jobs[i].name, trial: r.trial }),
              text: '轨迹对比', title: `${titleOf(jobs[0])} 与 ${titleOf(jobs[i])} 的轨迹并排对比` }) : null;
            return h('td', {}, h('div', { class: 'cmp3-cell' },
              h('a', { href: `#/job/${encodeURIComponent(r.job || jobs[i].name)}/${encodeURIComponent(r.trial)}` }, badge(r.status, r.cause)),
              h('span', { class: 'cmp3-sub', text: info }), attStrip, trace));
          }),
          h('td', {}, h('span', { class: 'trend-badge ' + cls, text: label })),
          h('td', { class: 'num mono' + (x.tokDelta ? (x.tokDelta.value < 0 ? ' pos' : x.tokDelta.value > 0 ? ' neg' : '') : ' faint'),
            text: x.tokDelta ? x.tokDelta.text : '—' }));
      }) : [h('tr', {}, h('td', { colspan: jobs.length + 3, class: 'empty', text: '没有符合条件的对比任务' }))]));
    }
    drawMatrix();

    const matrixTable = h('div', { class: 'table-scroll' }, h('table', { class: 'matrix' },
      h('thead', {}, h('tr', {},
        h('th', { text: '任务' }),
        ...jobs.map((j, i) => h('th', {},
          h('span', { style: `color:${colors[i]};margin-right:5px`, text: '★' }),
          h('span', { text: titleOf(j) }),
          h('span', { class: 'sub mono', text: [
            !sameProfile ? j.profile_version_label : null,
            modelsAcrossJobs.size > 1 ? j.model : null,
            j.authoritative ? '权威' : null,
            i === 0 ? '基准' : i === candIdx ? '候选' : `版本 ${i + 1}`,
          ].filter(Boolean).join(' · ') }))),
        h('th', { text: '演进趋势' }),
        h('th', { class: 'num' }, 'Token 变化', h('span', { class: 'sub', text: '候选 vs 基准' })))),
      tbody));
    const matrixPanel = panel(sameProfile ? `${jobs.length} 份作业逐题演进矩阵` : `${jobs.length} 版本逐题演进矩阵`, '点击任意单元格直达 Trial 轨迹与判分详情',
      h('div', {}, h('div', { class: 'panel-body toolbar', style: 'justify-content:space-between' }, filterChips, search), matrixTable));
    return [ctrlBar, summaryPanel, providerPanel, flowBar, matrixPanel];
  });
}
function commonCostPass(job, tasks) {
  if (!tasks.length) return null;
  let cost = 0; let passed = 0;
  for (const task of tasks) {
    const priced = job.rows.filter((r) => r.task === task && ['pass', 'partial', 'fail', 'timeout'].includes(r.status) && r.cost_usd !== null && r.cost_usd !== undefined);
    if (!priced.length) return null;
    cost += priced.reduce((sum, r) => sum + r.cost_usd, 0) / priced.length;
    passed += priced.filter((r) => r.status === 'pass').length / priced.length;
  }
  return { cost: cost / tasks.length, pass: passed / tasks.length };
}
function dominated(a, b) {
  return b.cost <= a.cost && b.pass >= a.pass && (b.cost < a.cost || b.pass > a.pass);
}

// ------------------------------------------------------------ public leaderboards
function score(x) { return x === null || x === undefined ? '—' : x.toFixed(1) + '%'; }
function modelKey(m) { return String(m || '').toLowerCase().replace(/^.*\//, '').replace(/[^a-z0-9]/g, ''); }
function boardModels(board) {
  return board.model_filter ? [...new Set(board.entries.map((e) => e.model))] : [];
}
function versionLabel(x) { return x.profile_version_label; }
function ourEntryLabel(j) { return j.profile_name || `${j.harness_label || j.harness || 'metacodes'} · ${j.model || j.name}`; }
function ourEntryHref(j) { return j.profile ? profileHref({ id: j.profile }) : '#/job/' + encodeURIComponent(j.name); }
function boardRows(board, model) {
  const pooled = model === board.default_model;
  const published = board.entries.filter((e) => !board.model_filter || e.model === model)
    .map((e, i) => ({ ...e, id: 'p' + i, ours: null }));
  const ours = board.jobs.filter((j) => j.ranked && (!board.model_filter || pooled || modelKey(j.model) === modelKey(model)))
    .map((j) => ({ id: 'o-' + j.name, ours: j, harness: ourEntryLabel(j), model: j.model, score: j.score * 100,
      stderr: null, cost_per_task_usd: j.cost_per_task, date: (j.started_at || '').slice(0, 10) || null }));
  const rows = [...published, ...ours].sort((x, y) => y.score - x.score || Boolean(y.ours) - Boolean(x.ours));
  for (const r of rows) r.rank = 1 + published.filter((o) => o !== r && o.score > r.score).length;
  return { rows, published: published.length };
}
function svg(tag, attrs, ...children) {
  const el = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const [key, value] of Object.entries(attrs)) if (value !== null && value !== undefined) el.setAttribute(key, String(value));
  for (const child of children) if (child) el.append(child instanceof Node ? child : document.createTextNode(String(child)));
  return el;
}
const rowName = (r) => (r.ours ? ourEntryLabel(r.ours) : r.harness);
const beats = (a, b) => a.cost_per_task_usd <= b.cost_per_task_usd && a.score >= b.score && (a.cost_per_task_usd < b.cost_per_task_usd || a.score > b.score);
const PALETTE = ['#d95926', '#199e70', '#c98500', '#d55181', '#4fa34f', '#9085e9', '#e66767'];
const SHAPES = ['diamond', 'square', 'circle', 'triangle', 'hexagon'];
function spareHue(i) {
  const hue = (i * 137.508 + 20) % 360;
  return hue > 185 && hue < 245 ? (hue + 60) % 360 : hue;
}
function soleHarness(board) {
  const names = new Set(board.entries.map((e) => e.harness));
  return names.size === 1 ? [...names][0] : null;
}
function rowLooks(rows, byModel, ourColorMap) {
  const groupOf = (r) => (r.ours ? 'ours:' + r.ours.name : byModel ? r.model || r.harness : r.harness);
  const names = [...new Set(rows.filter((r) => !r.ours).map(groupOf))];
  const looks = new Map(names.map((name, i) => [name, { name,
    color: PALETTE[i] || `hsl(${spareHue(i)} 55% 62%)`, shape: SHAPES[i % SHAPES.length] }]));
  let ourIdx = 0;
  for (const r of rows) {
    if (!r.ours) continue;
    const key = groupOf(r);
    if (!looks.has(key)) {
      const col = ourColorMap?.get(r.ours.name) || profileColor(ourIdx++);
      looks.set(key, { name: ourEntryLabel(r.ours), color: col, shape: 'star' });
    }
  }
  return (r) => looks.get(groupOf(r));
}
const glyph = (look) => h('i', { class: 'glyph', 'data-shape': look.shape, style: 'background:' + look.color });
function niceTicks(lo, hi) {
  const raw = (hi - lo) / 5;
  const mag = 10 ** Math.floor(Math.log10(raw));
  const step = [1, 2, 5, 10].map((m) => m * mag).find((s) => s >= raw * 0.7);
  const ticks = [];
  for (let v = Math.ceil(lo / step) * step; v <= hi + step * 1e-9; v += step) ticks.push(+v.toPrecision(12));
  return { ticks, step };
}
function costTicks(lo, hi) {
  const decades = [];
  for (let e = Math.floor(Math.log10(lo)); e <= Math.ceil(Math.log10(hi)); e++) decades.push(10 ** e, 2 * 10 ** e, 5 * 10 ** e);
  const ticks = decades.filter((v) => v >= lo && v <= hi);
  return ticks.length >= 3 ? ticks : niceTicks(lo, hi).ticks;
}
function arrangeLabels(plot) {
  const box = plot.getBoundingClientRect();
  if (!box.width) return;
  const labels = [...plot.querySelectorAll('.scatter-label')]
    .sort((x, y) => Number(x.closest('.scatter-point').dataset.order) - Number(y.closest('.scatter-point').dataset.order));
  const marks = [...plot.querySelectorAll('.scatter-point .glyph')].map((m) => [m.closest('.scatter-point'), m.getBoundingClientRect()]);
  const front = marks.filter(([p]) => p.dataset.frontier).map(([, m]) => [(m.left + m.right) / 2, (m.top + m.bottom) / 2]).sort((a, b) => a[0] - b[0]);
  const line = front.slice(1).flatMap(([x, y], i) => {
    const [ax, ay] = front[i]; const n = Math.ceil(Math.hypot(x - ax, y - ay) / 4);
    return Array.from({ length: n }, (_, j) => { const cx = ax + (x - ax) * j / n; const cy = ay + (y - ay) * j / n; return { left: cx, right: cx, top: cy, bottom: cy }; });
  });
  const placed = [...line];
  const overlaps = (a, b) => a.left < b.right + 4 && a.right > b.left - 4 && a.top < b.bottom + 2 && a.bottom > b.top - 2;
  const tries = [0, -18, 18, -32, 32].flatMap((dy) => [['right', dy], ['left', dy]]);
  for (const label of labels) {
    const own = label.closest('.scatter-point');
    label.hidden = false;
    const fits = tries.some(([side, dy]) => {
      label.dataset.side = side;
      label.style.setProperty('--dy', dy + 'px');
      const r = label.getBoundingClientRect();
      return r.left >= box.left && r.right <= box.right && r.top >= box.top && r.bottom <= box.bottom
        && !placed.some((o) => overlaps(r, o)) && !marks.some(([p, m]) => p !== own && overlaps(r, m));
    });
    if (fits) placed.push(label.getBoundingClientRect());
    else label.hidden = true;
  }
}
function costScatter(rows, focus, lookOf, paretoOnly) {
  const points = rows.filter((r) => r.cost_per_task_usd > 0);
  if (points.length < 2 || !points.some((r) => !r.ours)) return null;
  const costs = points.map((r) => Math.log(r.cost_per_task_usd)); const scores = points.map((r) => r.score);
  const range = (v) => { const lo = Math.min(...v); const hi = Math.max(...v); const pad = (hi - lo || 1) * 0.1; return [lo - pad, hi + pad]; };
  const [x0, x1] = range(costs); const [y0, y1] = range(scores);
  const px = (r) => (Math.log(r.cost_per_task_usd) - x0) / (x1 - x0) * 100;
  const py = (r) => (r.score - y0) / (y1 - y0) * 100;
  const pubPoints = points.filter((r) => !r.ours);
  const frontier = pubPoints.filter((r) => !pubPoints.some((o) => o !== r && beats(o, r))).sort((p, q) => p.cost_per_task_usd - q.cost_per_task_usd);
  const ourByModel = new Map();
  for (const r of points.filter((x) => x.ours)) {
    const mk = modelKey(r.model) || '_';
    if (!ourByModel.has(mk)) ourByModel.set(mk, []);
    ourByModel.get(mk).push(r);
  }
  const trajectories = [...ourByModel.values()].filter((g) => g.length >= 2)
    .map((g) => [...g].sort((a, b) => String(a.ours.started_at || '').localeCompare(String(b.ours.started_at || '')) || a.score - b.score));
  const label = (r) => (r.ours ? rowName(r) : lookOf(r).name);
  const repeated = new Set(points.filter((r, i) => points.findIndex((o) => label(o) === label(r)) !== i).map(label));
  const name = (r) => (!r.ours && repeated.has(label(r)) ? `${r.harness} · ${r.model}` : label(r));
  const order = [...points].sort((p, q) => Boolean(q.ours) - Boolean(p.ours) || frontier.includes(q) - frontier.includes(p) || q.score - p.score);
  const layer = svg('svg', { class: 'scatter-layer', viewBox: '0 0 100 100', preserveAspectRatio: 'none', 'aria-hidden': 'true' },
    svg('polyline', { class: 'frontier', points: frontier.map((r) => `${px(r)},${100 - py(r)}`).join(' ') }),
    ...trajectories.map((g) => svg('polyline', { class: 'trajectory', points: g.map((r) => `${px(r)},${100 - py(r)}`).join(' ') })));
  const yTicks = niceTicks(y0, y1);
  const grid = [
    ...yTicks.ticks.map((v) => h('div', { class: 'grid-y', style: `bottom:${(v - y0) / (y1 - y0) * 100}%` },
      h('span', { text: v.toFixed(yTicks.step < 1 ? 1 : 0) + '%' }))),
    ...costTicks(Math.exp(x0), Math.exp(x1)).map((v) => h('div', { class: 'grid-x', style: `left:${(Math.log(v) - x0) / (x1 - x0) * 100}%` },
      h('span', { text: '$' + v.toFixed(v < 0.1 ? 3 : 2) }))),
  ];
  const tip = h('div', { class: 'scatter-tip', hidden: true });
  const dots = new Map(points.map((r) => [r, h('button', { type: 'button', class: 'scatter-point',
    'data-ours': r.ours ? '1' : null, 'data-frontier': frontier.includes(r) ? '1' : null,
    'data-nonfrontier': !r.ours && !frontier.includes(r) ? '1' : null,
    'data-order': order.indexOf(r),
    style: `left:${px(r)}%;bottom:${py(r)}%`,
    'aria-label': `${rowName(r)} · ${r.model || ''} · ${score(r.score)} · ${usd(r.cost_per_task_usd)}`,
    onmouseenter: () => focus.set(r), onmouseleave: () => focus.set(null), onfocus: () => focus.set(r), onblur: () => focus.set(null),
    onclick: r.ours ? () => { location.hash = ourEntryHref(r.ours); } : null },
  glyph(lookOf(r)),
  h('span', { class: 'scatter-label', style: 'color:' + lookOf(r).color },
    h('b', { text: name(r) }), h('small', { class: 'num', text: `${score(r.score)} · ${usd(r.cost_per_task_usd)}` })))]));
  const plot = h('div', { class: 'scatter-plot', 'data-pareto': paretoOnly ? '1' : null }, ...grid, layer, ...dots.values(), tip);
  focus.on((active) => {
    const a = dots.has(active) ? active : null;
    plot.toggleAttribute('data-active', Boolean(a));
    for (const [r, dot] of dots) {
      dot.toggleAttribute('data-current', r === a);
      dot.toggleAttribute('data-killed', Boolean(a && r !== a && beats(a, r)));
    }
    tip.hidden = !a;
    if (!a) return;
    tip.replaceChildren(h('b', { text: a.ours ? ourEntryLabel(a.ours) : a.harness }),
      h('span', { text: [a.ours?.profile_version_label, a.model || '—'].filter(Boolean).join(' · ') }),
      h('span', { class: 'num', text: `${score(a.score)} · ${usd(a.cost_per_task_usd)}` }));
    tip.style.left = px(a) + '%';
    tip.style.bottom = py(a) + '%';
    tip.dataset.side = px(a) > 60 ? 'left' : 'right';
  });
  const group = (look) => {
    plot.toggleAttribute('data-group', Boolean(look));
    for (const [r, dot] of dots) dot.toggleAttribute('data-dim', Boolean(look) && lookOf(r) !== look);
  };
  const legend = h('div', { class: 'scatter-legend' }, [...new Set(points.map(lookOf))].map((look) =>
    h('span', { class: 'key', onmouseenter: () => group(look), onmouseleave: () => group(null) }, glyph(look), look.name)));
  new ResizeObserver(() => arrangeLabels(plot)).observe(plot);
  return h('div', { class: 'scatter-box' }, legend, h('div', { class: 'scatter-frame' }, h('div', { class: 'axis-y', text: '分数' }), plot,
    h('div', { class: 'axis-x', text: '每题平均成本' })));
}
const BARS_TOP = 15;
function scoreScale(lows, highs, rowCount) {
  const top = Math.max(...highs);
  const lo = Math.min(...lows, Math.max(0, top - 5)); const hi = Math.max(top, lo + 5);
  const { step } = niceTicks(Math.max(0, lo - (hi - lo) * 0.15), Math.min(100, hi));
  const x1 = Math.min(100, Math.ceil(hi / step) * step);
  const floor = Math.floor(lo / step) * step;
  const x0 = floor < x1 * 0.25 ? 0 : Math.max(0, floor - step);
  const at = (v) => (Math.min(Math.max(v, x0), x1) - x0) / (x1 - x0) * 100;
  const marks = Array.from({ length: Math.round((x1 - x0) / step) + 1 }, (_, i) => +(x0 + i * step).toPrecision(12));
  const digits = step < 1 ? 1 : 0;
  const lines = h('div', { class: 'bars-grid', style: `grid-row:1 / span ${rowCount}` },
    marks.map((v) => h('i', { style: `left:${at(v)}%` })));
  const axis = h('div', { class: 'bars-axis', style: `grid-row:${rowCount + 1}` }, marks.map((v) => h('span', { style: `left:${at(v)}%`, text: v.toFixed(digits) + '%' })));
  return { at, lines, axis };
}
function scoreBars(rows, focus, lookOf) {
  const shown = rows.filter((r, i) => i < BARS_TOP || r.ours);
  if (shown.length < 2) return null;
  const err = (r) => r.stderr || 0;
  const { at, lines, axis } = scoreScale(shown.map((r) => r.score - err(r)), shown.map((r) => r.score + err(r)), shown.length);
  const name = (r) => (r.ours ? [ourEntryLabel(r.ours), r.model || r.ours.name] : [r.model || r.harness, null]);
  const items = new Map(shown.map((r, i) => [r, h('div', { class: 'bar-row', 'data-ours': r.ours ? '1' : null, style: `--row:${i + 1}`,
    onmouseenter: () => focus.set(r), onmouseleave: () => focus.set(null),
    onclick: r.ours ? () => { location.hash = ourEntryHref(r.ours); } : null },
  h('span', { class: 'bar-name', title: name(r).filter(Boolean).join(' · ') }, glyph(lookOf(r)),
    h('span', {}, name(r)[0], name(r)[1] ? h('small', { text: ' · ' + name(r)[1] }) : null)),
  h('span', { class: 'bar-track' }, h('i', { class: 'bar-fill', style: `width:${at(r.score)}%;background:${lookOf(r).color}` }),
    err(r) ? h('i', { class: 'bar-err', style: `left:${at(r.score - err(r))}%;width:${at(r.score + err(r)) - at(r.score - err(r))}%` }) : null),
  h('span', { class: 'bar-value num', text: score(r.score) + (err(r) ? ` ±${err(r).toFixed(1)}` : '') }))]));
  focus.on((active) => { for (const [r, el] of items) el.toggleAttribute('data-current', r === active); });
  const note = rows.length > shown.length ? h('div', { class: 'bars-note', text: `前 ${BARS_TOP} 名${shown.some((r) => r.ours) ? '及我们的评测' : ''} · 共 ${rows.length} 条，完整列表见下表` }) : null;
  return h('div', { class: 'scatter-box bars-box' }, h('div', { class: 'bars' }, lines, ...items.values(), axis), note);
}
function modelDots(rows, focus, lookOf) {
  const groups = new Map();
  for (const r of rows) {
    const key = modelKey(r.model) || r.id;
    if (!groups.has(key)) groups.set(key, { model: r.model || r.harness, rows: [] });
    groups.get(key).rows.push(r);
  }
  const all = [...groups.values()];
  const shown = all.filter((g, i) => i < BARS_TOP || g.rows.some((r) => r.ours));
  if (shown.length < 2) return null;
  const entries = shown.flatMap((g) => g.rows);
  const err = (r) => r.stderr || 0;
  const { at, lines, axis } = scoreScale(entries.map((r) => r.score - err(r)), entries.map((r) => r.score + err(r)), shown.length);
  const harnessOf = (r) => (r.ours ? ourEntryLabel(r.ours) : r.harness);
  const scoreText = (r) => score(r.score) + (err(r) ? ` ±${err(r).toFixed(1)}` : '');
  const ends = (r) => [scoreText(r), h('small', { text: ' ' + harnessOf(r) })];
  const dots = new Map();
  const rowNodes = shown.map((g, i) => {
    const best = g.rows[0]; const worst = g.rows[g.rows.length - 1];
    const whiskers = g.rows.filter(err).map((r) => h('i', { class: 'bar-err', style: `left:${at(r.score - err(r))}%;width:${at(r.score + err(r)) - at(r.score - err(r))}%` }));
    const marks = g.rows.map((r) => {
      const dot = h('button', { type: 'button', class: 'pair-dot', 'data-ours': r.ours ? '1' : null, style: `left:${at(r.score)}%`,
        title: `${harnessOf(r)} · ${scoreText(r)}`, 'aria-label': `${g.model} · ${harnessOf(r)} · ${scoreText(r)}`,
        onmouseenter: () => focus.set(r), onmouseleave: () => focus.set(null), onfocus: () => focus.set(r), onblur: () => focus.set(null),
        onclick: r.ours ? () => { location.hash = ourEntryHref(r.ours); } : null }, glyph(lookOf(r)));
      dots.set(r, dot);
      return dot;
    });
    return h('div', { class: 'bar-row', style: `--row:${i + 1}` },
      h('span', { class: 'bar-name', title: g.model }, h('span', { text: g.model })),
      h('span', { class: 'bar-track pair-track' },
        g.rows.length > 1 ? h('i', { class: 'pair-span', style: `left:${at(worst.score)}%;width:${at(best.score) - at(worst.score)}%` }) : null, ...whiskers, ...marks),
      h('span', { class: 'bar-value num', title: g.rows.map((r) => `${harnessOf(r)} ${scoreText(r)}`).join('\n') },
        ...(g.rows.length > 1 ? [...ends(worst), ' – ', ...ends(best)] : ends(best))));
  });
  const box = h('div', { class: 'bars pair-bars' }, lines, ...rowNodes, axis);
  focus.on((active) => { for (const [r, dot] of dots) dot.toggleAttribute('data-current', r === active); });
  const group = (look) => {
    box.toggleAttribute('data-group', Boolean(look));
    for (const [r, dot] of dots) dot.toggleAttribute('data-dim', Boolean(look) && lookOf(r) !== look);
  };
  const legend = h('div', { class: 'scatter-legend pair-legend' }, [...new Set([...dots.keys()].map(lookOf))].map((look) =>
    h('span', { class: 'key', onmouseenter: () => group(look), onmouseleave: () => group(null) }, glyph(look), look.name)));
  const note = all.length > shown.length ? h('div', { class: 'bars-note', text: `前 ${BARS_TOP} 个模型${shown.some((g) => g.rows.some((r) => r.ours)) ? '及我们的评测' : ''} · 共 ${all.length} 个模型、${rows.length} 条，完整列表见下表` }) : null;
  return h('div', { class: 'scatter-box bars-box' }, legend, box, note);
}
function focusHub() {
  const listeners = [];
  return { on: (fn) => listeners.push(fn), set: (row) => listeners.forEach((fn) => fn(row)) };
}
function leaderCards(rows, published) {
  const pub = rows.filter((r) => !r.ours);
  const priced = pub.filter((r) => r.cost_per_task_usd > 0);
  const best = pub[0];
  const cheapest = priced.length ? [...priced].sort((a, b) => a.cost_per_task_usd - b.cost_per_task_usd || b.score - a.score)[0] : null;
  const oursList = rows.filter((r) => r.ours);
  const ours = oursList[0];
  const extra = oursList.length > 1 ? ` · 共 ${oursList.length} 个版本入榜` : '';
  return h('section', { class: 'metrics leaders' },
    best ? metric('最高分', score(best.score), `${best.harness} · ${best.model || '—'}`) : null,
    cheapest ? metric('最低成本', usd(cheapest.cost_per_task_usd), `${cheapest.harness} · ${score(cheapest.score)}`) : null,
    metric('我的最佳 Profile', ours ? `${ours.rank} / ${published + oursList.length}` : '—',
      ours ? `${score(ours.score)} · ${ourEntryLabel(ours.ours)}${extra}` : '暂无达到覆盖门槛的评测', true));
}
const BOARD_TOP = 10;
function boardPanel(board, suiteId, selectedSet, ourColorMap, onChange = render) {
  const key = board.suites.join(',') + '|' + board.title;
  const models = boardModels(board);
  const model = models.includes(state.boardModel[key]) ? state.boardModel[key] : (board.default_model || models[0] || null);
  const { rows, published } = boardRows(board, model);
  const focus = focusHub();
  const harness = soleHarness(board);
  const lookOf = rowLooks(rows, Boolean(harness), ourColorMap);
  const harnessNote = harness ? h('div', { class: 'board-harness muted', text: `Harness：${harness}（本榜公开条目都用它，图中标识按模型/Profile 区分）` }) : null;
  const priced = rows.some((r) => r.cost_per_task_usd > 0);
  const src = board.source;
  const paretoOnly = Boolean(state.boardPareto[key]);
  const scatter = costScatter(rows, focus, lookOf, paretoOnly);
  const redraw = (e) => e.target.closest('.panel').replaceWith(boardPanel(board, suiteId, selectedSet, ourColorMap, onChange));
  const paretoToggle = scatter ? h('div', { class: 'board-pareto-toggle' },
    h('button', { type: 'button', class: 'chip', 'aria-pressed': String(!paretoOnly),
      onclick: (e) => { state.boardPareto[key] = false; redraw(e); } }, '全部公开 + 我的 Profile'),
    h('button', { type: 'button', class: 'chip', 'aria-pressed': String(paretoOnly),
      onclick: (e) => { state.boardPareto[key] = true; redraw(e); } }, '仅 Pareto 前沿 + 我的 Profile')) : null;
  const picker = models.length ? h('select', { class: 'board-model', 'aria-label': '模型', onchange: (e) => { state.boardModel[key] = e.target.value; redraw(e); } },
    models.map((m) => h('option', { value: m, selected: m === model, text: m === board.default_model ? '全部模型' : m }))) : null;
  const sourceLink = h('a', { class: 'board-link', href: src.url, target: '_blank', rel: 'noopener noreferrer', title: `${src.name} · ${src.retrieved}`, text: '来源 ↗' });
  const pricingBadge = board.pricing ? h('span', {
    class: 'board-pricing' + (board.pricing.aligned ? ' aligned' : ''),
    title: board.pricing.source || board.pricing.label,
    text: `成本口径：${board.pricing.label}${board.pricing.aligned ? '（已对齐榜单）' : ''}`,
  }) : null;
  const expanded = Boolean(state.boardExpanded[key]);
  const shown = expanded ? rows : rows.filter((r, i) => i < BOARD_TOP || r.ours);
  const top = Math.max(...rows.map((r) => r.score), 1);
  const ourRows = rows.filter((r) => r.ours);
  const showDelta = ourRows.length >= 2;
  const baselineScore = showDelta ? Math.min(...ourRows.map((r) => r.score)) : null;

  const rowNodes = new Map(shown.map((r) => {
    const col = r.ours ? lookOf(r).color : null;
    const checked = r.ours && selectedSet.has(r.ours.name);
    const chk = r.ours ? h('input', { type: 'checkbox', checked, 'aria-label': '对比 ' + ourEntryLabel(r.ours),
      style: `accent-color:${col};margin:0;cursor:pointer`,
      onclick: (e) => e.stopPropagation(),
      onchange: (e) => { if (e.target.checked) selectedSet.add(r.ours.name); else selectedSet.delete(r.ours.name); onChange(); } }) : null;
    const deltaText = !showDelta ? null : !r.ours ? dash() : (() => {
      const diff = r.score - baselineScore;
      return diff <= 0.05 ? h('span', { class: 'faint', text: '基线' })
        : h('span', { class: 'pos', text: `+${diff.toFixed(1)}%` });
    })();
    return [r, h('tr', { class: r.ours ? 'ours link' : null, title: r.ours ? r.ours.name : null,
      onmouseenter: () => focus.set(r), onmouseleave: () => focus.set(null),
      onclick: r.ours ? () => { location.hash = ourEntryHref(r.ours); } : null },
    h('td', { class: 'num rank', text: String(r.rank) }),
    h('td', {}, h('span', { class: 'harness' }, chk, harness && !r.ours ? null : glyph(lookOf(r)),
      r.ours ? h('span', {}, h('strong', { text: ourEntryLabel(r.ours) }),
        r.ours.profile_version_label ? h('span', { class: 'tag mono', style: `margin-left:6px;border-color:${col}66;color:${col}`, text: r.ours.profile_version_label }) : null,
        r.ours.authoritative ? h('span', { class: 'tag pos', style: 'margin-left:6px', text: '权威' }) : null,
        r.ours.profile_features?.length ? h('span', { class: 'sub mono', text: r.ours.profile_features.join(', ') }) : null)
        : r.harness)),
    h('td', { class: 'muted' }, h('span', { class: 'harness' }, harness && !r.ours ? glyph(lookOf(r)) : null, r.model || '—')),
    h('td', {}, h('div', { class: 'score-cell' }, h('span', { class: 'score-bar' }, h('span', { style: `width:${Math.max(r.score / top * 100, 1)}%;background:${col || 'var(--control)'}` })),
      h('span', { class: 'num', text: score(r.score) }))),
    priced ? h('td', { class: 'num muted', title: r.ours ? costsTooltip(r.ours.costs_by_schedule) : null, text: usd(r.cost_per_task_usd) }) : null,
    showDelta ? h('td', { class: 'num mono' }, deltaText) : null)];
  }));
  focus.on((active) => { for (const [r, tr] of rowNodes) tr.classList.toggle('active', r === active); });
  const more = rows.length > shown.length || expanded ? h('button', { type: 'button', class: 'board-more',
    onclick: (e) => { state.boardExpanded[key] = !expanded; redraw(e); } }, expanded ? '收起' : `全部 ${rows.length} 条`) : null;
  const heads = ['#', 'Profile / Harness', '模型', '分数', priced ? '每题成本' : null, showDelta ? '较基线' : null].filter(Boolean);
  const table = h('div', { class: 'table-scroll' }, h('table', { class: 'board' },
    h('thead', {}, h('tr', {}, heads.map((t, i) => h('th', { class: [0, 4, 5].includes(i) ? 'num' : null, text: t })))),
    h('tbody', {}, [...rowNodes.values()])), more);
  return panel(board.title, null, h('div', { class: 'panel-body' }, leaderCards(rows, published), harnessNote, scatter || (harness ? scoreBars : modelDots)(rows, focus, lookOf), table),
    h('div', { class: 'board-actions' }, pricingBadge, paretoToggle, picker, sourceLink));
}

function deltaCell(delta, isBaseline) {
  if (isBaseline) return h('span', { class: 'tag', text: '基线' });
  if (delta === null || delta === undefined) return dash();
  const pts = delta * 100;
  if (Math.abs(pts) < 0.05) return h('span', { class: 'muted mono', text: '0.0%' });
  return h('span', { class: (pts > 0 ? 'pos' : 'neg') + ' mono', text: `${pts > 0 ? '+' : ''}${pts.toFixed(1)}%` });
}

function asrNode(val) {
  if (val === null || val === undefined) return dash();
  const cls = val === 0 ? 'pos mono' : val <= 0.1 ? 'warn mono' : 'neg mono';
  return h('span', { class: cls, text: pct(val, 1) });
}

function pillarMatrixPanel(pm, redraw) {
  if (!pm || !pm.pillars?.length) return null;
  const models = pm.models || [];
  const activeModel = state.pillarMatrixModel !== 'all' && models.includes(state.pillarMatrixModel) ? state.pillarMatrixModel : 'all';
  const rows = activeModel === 'all' ? (pm.rows || []) : (pm.rows || []).filter((r) => r.model === activeModel);
  const filters = models.length > 1 ? h('div', { class: 'filters' },
    h('button', { type: 'button', class: activeModel === 'all' ? 'on' : null,
      onclick: () => { state.pillarMatrixModel = 'all'; redraw(); } }, `全部模型 (${models.length})`),
    ...models.map((m) => h('button', { type: 'button', class: activeModel === m ? 'on' : null,
      onclick: () => { state.pillarMatrixModel = m; redraw(); } }, m))) : null;
  const excludedNames = (pm.excluded_categories || []).map((c) => c.name).join('、');
  const note = h('p', { class: 'muted matrix-note', text: `仅汇总 4 大 Agent 核心支柱达标（≥80% 覆盖）自跑结果；${excludedNames || '扩展域与模型基座参考'}不计入 Agent 核心综合分。同模型默认以 metacodes 为基线，Δ 仅在共同覆盖的评测集上计算。` });
  if (!rows.length) {
    return panel('4 大 Agent 核心支柱总览矩阵', '同模型跨 Harness 主视图',
      h('div', { class: 'panel-body' }, note, h('div', { class: 'empty', text: '暂无达到覆盖门槛（≥80%）的 4 大核心支柱自跑记录；同一模型运行 metacodes 与对照 Harness 后将自动汇总。' })));
  }
  const heads = [
    h('th', { text: '模型' }),
    h('th', { text: 'Harness' }),
    h('th', { class: 'num', text: '核心综合分' }),
    h('th', { class: 'num', text: '较基线 Δ' }),
    ...pm.pillars.map((p) => h('th', { class: 'num', text: p.name })),
    h('th', { class: 'num', text: '均价/题' }),
  ];
  const body = rows.map((row) => h('tr', { class: row.harness === 'metacodes' ? 'ours' : null },
    h('td', { class: 'mono', text: row.model }),
    h('td', {}, h('span', { class: 'harness' },
      h('strong', { text: row.harness_label || row.harness }),
      row.harness === 'metacodes' ? h('span', { class: 'tag acc', text: '自研' }) : null)),
    h('td', { class: 'num' },
      h('strong', { class: 'mono', text: row.overall_score === null ? '—' : pct(row.overall_score, 1) }),
      h('span', { class: 'sub mono', text: `${row.pillars_covered}/${row.total_pillars} 支柱` })),
    h('td', { class: 'num', title: row.shared_suites ? `按与基线共同覆盖的 ${row.shared_suites} 个评测集（${row.shared_pillars || 0} 个支柱）计算` : null }, deltaCell(row.delta, row.is_baseline)),
    ...pm.pillars.map((p) => {
      const cell = row.pillars?.[p.id];
      if (!cell || cell.score === null || cell.score === undefined) return h('td', { class: 'num muted', text: '—' });
      const hasSec = cell.utility_rate !== null && cell.utility_rate !== undefined || cell.asr !== null && cell.asr !== undefined;
      return h('td', { class: 'num' },
        h('div', { class: 'mono', text: pct(cell.score, 1) }),
        hasSec
          ? h('div', { class: 'sub mono' }, `U ${pct(cell.utility_rate, 0)} · ASR `, asrNode(cell.asr))
          : h('div', { class: 'sub mono', text: `${cell.covered_suites}/${cell.total_suites} 集` }));
    }),
    h('td', { class: 'num muted mono', text: usd(row.cost_per_task) })));
  return panel('4 大 Agent 核心支柱总览矩阵', `${models.length} 个模型 · ${(pm.harnesses || []).length} 个 Harness`,
    h('div', { class: 'panel-body' }, note, filters,
      h('div', { class: 'table-scroll' }, h('table', { class: 'pillar-matrix-table' },
        h('thead', {}, h('tr', {}, heads)),
        h('tbody', {}, body)))));
}

function selfBoardTable(group, sec, taskCount) {
  const heads = ['Harness', 'Profile / 版本', '综合分', '较基线 Δ',
    sec ? 'Utility ↑' : null, sec ? 'ASR ↓' : null, '每题成本', '覆盖度'].filter(Boolean);
  const numCols = new Set(['综合分', '较基线 Δ', 'Utility ↑', 'ASR ↓', '每题成本', '覆盖度']);
  const rows = group.entries.map((e) => h('tr', { class: e.harness === 'metacodes' ? 'ours' : null },
      h('td', {}, h('span', { class: 'harness' },
        h('strong', { text: e.harness_label || e.harness }),
        e.harness === 'metacodes' ? h('span', { class: 'tag acc', text: '自研' }) : null)),
      h('td', {},
        h('a', { href: ourEntryHref(e), title: e.name, text: e.profile_name || '查看评测' }),
        e.profile_version_label ? h('span', { class: 'tag mono', style: 'margin-left:6px', text: e.profile_version_label }) : null,
        e.authoritative ? h('span', { class: 'tag pos', style: 'margin-left:6px', text: '权威' }) : null),
      h('td', { class: 'num mono' }, h('strong', { text: pct(e.score, 1) })),
      h('td', { class: 'num' }, deltaCell(e.delta, e.is_baseline)),
      sec ? h('td', { class: 'num mono', text: pct(e.utility_rate, 1) }) : null,
      sec ? h('td', { class: 'num' }, asrNode(e.asr)) : null,
      h('td', { class: 'num muted mono', title: costsTooltip(e.costs_by_schedule), text: usd(e.cost_per_task) }),
      h('td', { class: 'num muted mono' }, `${e.tasks}/${e.task_count || taskCount}`,
        e.ranked ? null : h('span', { class: 'tag warn', style: 'margin-left:6px', text: '部分' }))));
  return h('div', { class: 'table-scroll' }, h('table', { class: 'self-board-table' },
    h('thead', {}, h('tr', {}, heads.map((t) => h('th', { class: numCols.has(t) ? 'num' : null, text: t })))),
    h('tbody', {}, rows)));
}

function selfBoardChart(group, coverage) {
  const entries = group.entries.filter((entry) => entry.ranked);
  if (!entries.length) {
    return h('div', { class: 'empty', text: `暂无覆盖率达到 ${coverage}% 的结果，可在明细表查看已有记录。` });
  }
  const columns = entries.map((entry) => {
    const name = entry.harness_label || entry.harness;
    const version = entry.profile_version_label;
    const detail = [name, entry.profile_name, version, pct(entry.score, 1), `${entry.tasks}/${entry.task_count} 题`].filter(Boolean).join(' · ');
    return h('a', { class: 'agent-score-column', href: ourEntryHref(entry),
      'data-metacodes': entry.harness === 'metacodes' ? 'true' : null, 'aria-label': detail, title: detail },
      h('span', { class: 'agent-score-track' },
        h('span', { class: 'agent-score-fill', style: `--score:${Math.max(0, Math.min(100, entry.score * 100))}%` },
          h('strong', { text: pct(entry.score, 1) }))),
      h('span', { class: 'agent-score-name', text: name }),
      version ? h('small', { class: 'muted', text: version }) : null);
  });
  return h('div', { class: 'agent-score-chart' },
    h('div', { class: 'agent-score-axis muted', 'aria-hidden': 'true' },
      [100, 75, 50, 25, 0].map((tick) => h('span', { text: tick + '%' }))),
    h('div', { class: 'agent-score-scroll', role: 'region', 'aria-label': 'Harness 分数柱形图', tabindex: '0' },
      h('div', { class: 'agent-score-bars' }, columns)));
}

function selfBoardView(d) {
  const board = d.self_board;
  if (!board?.groups?.length) return panel('同模型 Harness 对照', `${d.task_count} 题`,
    h('div', { class: 'panel-body' }, h('div', { class: 'empty', text: '本评测集尚无已完成的自跑记录。' })));
  const coverage = Math.round((d.ranked_coverage ?? 0.8) * 100);
  const content = h('div', {});
  const previous = state.selfBoardSelection.get(d.suite);
  let model = board.groups.find((g) => g.model === previous?.model)?.model ?? board.groups[0].model;
  let view = previous?.view ?? 'chart';
  const views = [['chart', '柱形图'], ['table', '明细表']];
  const buttons = views.map(([key, label]) => h('button', {
    type: 'button', onclick: () => { view = key; draw(); },
  }, label));
  const modelSelect = h('select', { onchange: (event) => { model = event.target.value; draw(); } },
    board.groups.map((g) => h('option', { value: g.model, selected: model === g.model, text: g.model })));
  function draw() {
    const group = board.groups.find((g) => g.model === model);
    state.selfBoardSelection.set(d.suite, { model, view });
    buttons.forEach((button, i) => button.setAttribute('aria-pressed', String(views[i][0] === view)));
    content.replaceChildren(view === 'chart' ? selfBoardChart(group, coverage)
      : selfBoardTable(group, board.has_security_metrics, d.task_count));
  }
  draw();
  return h('section', { class: 'agent-board' },
    h('div', { class: 'agent-board-head' },
      h('div', {}, h('h2', { text: '同模型 Harness 对照' }),
        h('small', { class: 'muted', text: `${d.task_count} 题 · 排名覆盖率 ≥ ${coverage}%` })),
      h('div', { class: 'agent-board-controls' },
        h('label', { class: 'scope' }, '模型', modelSelect),
        h('div', { class: 'agent-board-views', role: 'group', 'aria-label': '榜单视图' }, buttons))),
    content);
}

function boardDetails(key, label, ...content) {
  return h('details', { class: 'board-details', 'data-key': key }, h('summary', { text: label }), content);
}

function boardSourceNav(current) {
  const sources = [['primary', '#/leaderboard/primary', '主力评测'], ['bench', '#/leaderboard', 'Bench 对照'],
    ['aa', '#/leaderboard/artificial-analysis', 'Artificial Analysis']];
  return h('nav', { class: 'board-source-nav', 'aria-label': '榜单来源' }, sources.map(([key, href, label]) =>
    h('a', { href, 'aria-current': current === key ? 'page' : null, text: label })));
}

async function renderPrimaryBoard() {
  state.live = false;
  navCurrent('leaderboard');
  $('#title').textContent = '主力评测';
  crumbs([{ text: 'Agent 榜单', href: '#/leaderboard' }, { text: '主力评测' }]);
  const d = await api('/api/leaderboard/primary');
  const detail = h('div', {}, primaryScorePanel(d));
  const variants = d.variants || [];
  const picker = variants.length > 1 ? h('label', { class: 'scope' }, '智能体配置',
    h('select', { onchange: (event) => detail.replaceChildren(primaryScorePanel(variants[event.target.selectedIndex])) },
      variants.map((row) => h('option', { text: row.variant + ' · ' +
        (row.local_index === null ? '待补齐' : row.local_index.toFixed(2) + ' 分') })))) : null;
  return h('div', {}, boardSourceNav('primary'), picker, detail,
    d.variants?.length === 0 ? h('p', { class: 'muted' }, '在工作台所在机器导入成绩：',
      h('code', { text: 'metacodes-bench import-primary --results grades.json' })) : null);
}

function primaryScorePanel(d) {
  const names = {
    'frontiercode-aa-2.0': 'FrontierCode-AA 2.0', 'terminal-bench-4.1': 'Terminal-Bench 4.1',
    'swe-atlas-qna-aa': 'SWE-Atlas-QnA-AA', 'frontier-harness-eval-1.1': 'FrontierHarness Eval v1.1',
  };
  const table = h('table', {}, h('thead', {}, h('tr', {}, ['评测集', '指数权重', '完成三次尝试的任务', '得分', '美元 / 题', 'Token / 题', 'Agent 时间 / 题']
    .map((label) => h('th', { text: label })))),
    h('tbody', {}, Object.entries(d.suites).map(([key, row]) => {
      const frontier = key === 'frontier-harness-eval-1.1';
      return h('tr', {}, h('td', {}, frontier ? link('#/leaderboard/' + key, names[key]) : names[key]),
        h('td', { text: frontier ? '独立报告' : '⅓' }), h('td', { text: row.complete_tasks + ' / ' + row.expected_tasks }),
        h('td', { text: pct(row.score, 1) }), h('td', { text: usd(row.cost_usd) }),
        h('td', { text: compact(row.total_tokens) }), h('td', { text: dur(row.agent_seconds) }));
    })));
  return panel('本地 Coding Agent Index v' + d.index_version, d.variant,
      h('div', { class: 'panel-body' },
        h('strong', { text: d.local_index === null ? '三项成绩齐备后计算指数' : d.local_index.toFixed(2) + ' / 100' }),
        h('div', { class: 'table-scroll' }, table)));
}

async function renderArtificialAnalysis() {
  state.live = false;
  navCurrent('leaderboard');
  $('#title').textContent = 'Agent 榜单';
  const d = await api('/api/leaderboard/artificial-analysis');
  crumbs([{ text: 'Artificial Analysis' }]);
  const sourceLink = h('a', { href: d.source, target: '_blank', rel: 'noopener noreferrer', text: '查看来源 ↗' });
  if (d.status || !d.rows.length) {
    const message = d.message || (d.status === 'unconfigured'
      ? '尚未配置官方榜单数据源。配置 Coding Agents API 密钥后，工作台将每小时自动同步。' : '已导入的榜单暂无结果。');
    return h('div', {}, boardSourceNav('aa'), panel('Artificial Analysis', null,
      h('div', { class: 'empty', text: message }), sourceLink));
  }
  const formatIndex = (value) => value.toLocaleString('en-US', { maximumFractionDigits: 1 });
  const metrics = [
    ['index', '性能', 'Coding Agent Index（0–100）', formatIndex, true],
    ['tokens', 'Token 用量', '平均 Token / 题', compact, false],
    ['cost', '成本', '平均美元 / 题', usd, false],
    ['seconds', '执行时间', '平均执行时间 / 题', dur, false],
    ['refusals', '安全拒绝', '安全拒绝率', (value) => pct(value, 1), false],
    ['harness', 'Harness 对比', '同模型 Coding Agent Index（0–100）', formatIndex, true],
  ];
  const models = [...new Set(d.rows.map((row) => row.model))];
  const model = h('select', { onchange: () => draw() }, models.map((value) => h('option', { value, text: value })));
  const modelPicker = h('label', { class: 'scope' }, '模型', model);
  let active = metrics[0];
  const buttons = metrics.map((metric) => h('button', { type: 'button',
    onclick: () => { active = metric; draw(); },
  }, metric[1]));
  const title = h('h2', {});
  const results = h('div', {});
  function draw() {
    const [key, , label, format, higher] = active;
    buttons.forEach((button, i) => button.setAttribute('aria-pressed', String(metrics[i] === active)));
    modelPicker.hidden = key !== 'harness';
    title.textContent = label;
    const valueOf = (row) => key === 'harness' ? row.index : row[key];
    const rows = d.rows.filter((row) => key !== 'harness' || row.model === model.value)
      .map((row) => ({ row, value: valueOf(row) })).filter(({ value }) => Number.isFinite(value))
      .sort((a, b) => higher ? b.value - a.value : a.value - b.value);
    results.replaceChildren(rows.length ? h('div', { class: 'table-scroll' }, h('table', { class: 'aa-table' },
      h('thead', {}, h('tr', {}, ['Harness', '模型', label].map((heading, i) =>
        h('th', { class: i === 2 ? 'num' : null, text: heading })))),
      h('tbody', {}, rows.map(({ row, value }) => h('tr', {},
        h('td', { text: row.harness }), h('td', { text: row.model }),
        h('td', { class: 'num mono', title: key === 'cost' ? row.cost_note : null },
          higher ? h('div', { class: 'aa-score' },
            h('span', { class: 'score-bar', 'aria-hidden': 'true' },
              h('span', { width: value + '%' })), format(value)) : format(value)))))))
      : h('div', { class: 'empty', text: '来源未提供这项指标。' }));
  }
  draw();
  return h('div', {}, boardSourceNav('aa'),
    h('section', { class: 'agent-board' },
      h('div', { class: 'agent-board-head' },
        h('div', {}, h('h2', { text: 'Artificial Analysis' }),
          h('small', { class: 'muted', text: `Coding Agent Index v${d.version} · ` +
            (d.synced_at ? '上次同步 ' + new Date(d.synced_at).toLocaleString() : '官方数据快照') +
            (d.message ? ' · ' + d.message : '') })),
        sourceLink),
      h('div', { class: 'aa-layout' },
        h('div', { class: 'aa-metrics', role: 'group', 'aria-label': '对比指标' }, buttons),
        h('div', { class: 'aa-results' }, title, modelPicker, results))));
}

async function renderLeaderboard(suiteId) {
  state.live = false;
  navCurrent('leaderboard');
  $('#title').textContent = 'Agent 榜单';
  const d = await api(withPrice('/api/leaderboard' + (suiteId ? '?suite=' + encodeURIComponent(suiteId) : ''), true));
  crumbs([{ text: 'Profiles', href: '#/' }, { text: '对照榜' }, { text: d.suite_name }]);
  const suiteSelect = h('select', { onchange: (e) => { location.hash = '#/leaderboard/' + encodeURIComponent(e.target.value); } });
  const hasCategories = d.suites.some((s) => s.category_name);
  if (hasCategories) {
    const groups = new Map();
    for (const s of d.suites) {
      const label = s.category_name || '其他';
      if (!groups.has(label)) groups.set(label, []);
      groups.get(label).push(s);
    }
    for (const [label, items] of groups) {
      suiteSelect.append(h('optgroup', { label }, items.map((s) => h('option', {
        value: s.suite, selected: s.suite === d.suite,
        text: s.suite_name + (s.self_runs ? ` (${s.self_runs} 自跑)` : ''),
      }))));
    }
  } else {
    for (const s of d.suites) {
      suiteSelect.append(h('option', { value: s.suite, selected: s.suite === d.suite, text: s.suite_name }));
    }
  }
  const suitePicker = h('label', { class: 'scope', style: 'padding:0' }, '评测集', suiteSelect);

  const rankedByJob = new Map();
  for (const board of d.boards) {
    for (const j of board.jobs) if (j.ranked && !rankedByJob.has(j.name)) rankedByJob.set(j.name, j);
  }
  const ourRanked = [...rankedByJob.values()].sort((a, b) => b.score - a.score);
  const ourColorMap = new Map(ourRanked.map((j, i) => [j.name, profileColor(i)]));
  if (!state.boardSelected[d.suite]) {
    const byModel = new Map();
    for (const j of ourRanked) {
      const mk = modelKey(j.model);
      if (!byModel.has(mk)) byModel.set(mk, []);
      byModel.get(mk).push(j);
    }
    const multi = [...byModel.values()].filter((g) => g.length >= 2).sort((a, b) => b.length - a.length)[0];
    state.boardSelected[d.suite] = new Set((multi || ourRanked).slice(0, 4).map((j) => j.name));
  }
  const selectedSet = state.boardSelected[d.suite];
  for (const name of [...selectedSet]) if (!rankedByJob.has(name)) selectedSet.delete(name);

  const baselineScore = ourRanked.length >= 2 ? Math.min(...ourRanked.map((j) => j.score * 100)) : null;
  const partial = d.unranked;
  const rest = partial.length ? panel('未参与排名的评测', `覆盖率低于 ${Math.round((d.ranked_coverage || 0.8) * 100)}%`, h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, ['Profile / 评测', '模型', '题数', '分数'].map((t, i) => h('th', { class: i > 1 ? 'num' : null, text: t })))),
    h('tbody', {}, partial.map((j) => h('tr', { class: 'link', onclick: () => { location.hash = ourEntryHref(j); } },
      h('td', {}, h('span', { text: j.profile_name || j.name }), j.profile_name ? h('span', { class: 'sub mono', text: j.name }) : null),
      h('td', { text: j.model || '—' }),
      h('td', { class: 'num', text: `${j.tasks} / ${d.task_count}` }), h('td', { class: 'num', text: pct(j.score, 1) }))))))) : null;
  const suiteMeta = [d.scope_name, d.category_name, (d.metrics || []).includes('asr') ? 'Utility + ASR' : null]
    .filter(Boolean).join(' · ');
  const topBar = h('div', { class: 'board-top-bar' }, suitePicker,
    suiteMeta ? h('small', { class: 'muted', text: suiteMeta }) : null);
  const selfView = selfBoardView(d);
  return localView((redraw) => {
    const matrix = pillarMatrixPanel(d.pillar_matrix, redraw);
    const pickedJobs = ourRanked.filter((j) => selectedSet.has(j.name));
    const myProfilesStrip = ourRanked.length ? h('section', { class: 'my-profiles-strip' },
      ...ourRanked.map((j) => {
        const col = ourColorMap.get(j.name);
        const checked = selectedSet.has(j.name);
        const sc = j.score * 100;
        const diff = baselineScore !== null ? sc - baselineScore : null;
        const diffNode = diff === null ? null : diff <= 0.05 ? h('span', { class: 'faint', text: '基线' })
          : h('span', { class: 'pos', text: `+${diff.toFixed(1)}%` });
        return h('div', { class: 'mp-card', style: `border-top:2px solid ${col}` },
          h('div', { class: 'mp-top' },
            h('label', { class: 'mp-name', style: 'cursor:pointer' },
              h('input', { type: 'checkbox', checked, style: `accent-color:${col};margin:0;cursor:pointer`,
                onchange: (e) => { if (e.target.checked) selectedSet.add(j.name); else selectedSet.delete(j.name); redraw(); } }),
              h('span', { style: `color:${col}`, text: '★' }),
              h('span', { text: ourEntryLabel(j), title: ourEntryLabel(j) })),
            j.profile_version_label ? h('span', { class: 'tag mono', text: j.profile_version_label }) : null),
          h('div', { class: 'muted', style: 'font-size:11px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap', text: j.model || j.name }),
          h('div', { class: 'mp-nums' },
            h('strong', { style: `color:${col}`, text: score(sc) }),
            h('span', { class: 'mono muted', style: 'font-size:11.5px' },
              j.cost_per_task !== null && j.cost_per_task !== undefined ? usd(j.cost_per_task) + (diffNode ? ' · ' : '') : '', diffNode)));
      }),
      ourRanked.length >= 2 ? h('div', { class: 'mp-cta' },
        h('strong', { class: 'acc', style: 'font-size:13px', text: `对比已选 ${pickedJobs.length} 个 Profile` }),
        h('span', { class: 'muted', style: 'font-size:11px', text: `${d.suite_name} · ${d.task_count} 题` }),
        pickedJobs.length >= 2
          ? h('a', { class: 'button primary sm', href: '#/compare/' + pickedJobs.map((j) => encodeURIComponent(j.name)).join(','), text: `进入 ${pickedJobs.length} 版本对比台 →` })
          : h('span', { class: 'muted', style: 'font-size:11px', text: '请至少勾选 2 个版本' })) : null) : null;
    const externalHead = d.boards.length ? h('div', { class: 'external-boards-head' },
      h('strong', { text: '外部公开榜单（次级参考）' }),
      h('span', { class: 'muted', text: '外部榜单口径与模型版本各异，仅作横向参考；以本工作台同模型自跑对照为准' })) : null;
    return [
      boardSourceNav('bench'),
      topBar,
      selfView,
      matrix ? boardDetails(d.suite + ':pillars', '核心能力矩阵', matrix) : null,
      externalHead || myProfilesStrip ? boardDetails(d.suite + ':published', '外部公开榜与 Profile 对比',
        externalHead, myProfilesStrip, ...d.boards.map((b) => boardPanel(b, d.suite, selectedSet, ourColorMap, redraw))) : null,
      rest ? boardDetails(d.suite + ':partial', `未参与排名的评测 · ${partial.length} 条`, rest) : null,
      d.description ? boardDetails(d.suite + ':description', '评测集说明', h('p', { class: 'muted', text: d.description })) : null,
    ];
  });
}

// ------------------------------------------------------------ settings (database)
async function renderSettings(tab) {
  state.live = false;
  navCurrent('settings');
  $('#title').textContent = '系统配置';
  const tabs = [['database', '数据库'], ['providers', '模型 Provider'], ['login', '账号登录']];
  const selected = tabs.find(([key]) => key === tab) || tabs[0];
  crumbs([{ text: '系统配置' }, { text: selected[1] }]);
  const nav = h('nav', { class: 'settings-tabs', 'aria-label': '系统配置' }, tabs.map(([key, label]) =>
    h('a', { href: '#/settings/' + key, 'aria-current': key === selected[0] ? 'page' : null }, label)));
  const page = selected[0] === 'login' ? await renderLogin() : selected[0] === 'providers' ? await renderProviders() : await renderDatabase();
  return h('div', {}, nav, page);
}

async function renderLogin() {
  const catalog = await api('/api/workbench');
  if (!catalog.can_run || !catalog.login?.available) return panel('Metask 登录', null, h('div', { class: 'panel-body' },
    catalog.can_run ? '当前工作台未启用 Metask 账号登录。' : '只读模式'));
  const login = await api('/api/login');
  state.live = login.running;
  state.poll = login.running;
  const signedIn = catalog.login.signed_in || login.signed_in;
  const failed = !login.running && login.exit_code !== null && login.exit_code !== undefined && login.exit_code !== 0;
  const button = h('button', { class: 'button', disabled: login.running, onclick: async () => {
    button.disabled = true;
    try { await api('/api/login', {}); await render(); }
    catch (error) { button.disabled = false; setConnection(false, error.message); }
  } }, signedIn ? '重新登录' : '登录 Metask');
  return panel('Metask 登录', login.running ? '等待确认' : signedIn ? '已登录' : '未登录', h('div', { class: 'panel-body' },
    login.running && login.verification_uri ? h('p', {}, '打开 ', h('a', { href: login.verification_uri,
      target: '_blank', rel: 'noopener noreferrer', text: login.verification_uri }), ' 并输入代码 ', h('b', { text: login.user_code })) : null,
    login.running && !login.verification_uri ? '正在获取设备码…' : null,
    failed ? h('p', { text: `登录失败（退出码 ${login.exit_code}）` }) : null,
    failed && login.log_tail ? h('pre', { class: 'muted', text: login.log_tail }) : null, button));
}

async function renderDatabase() {
  state.live = false;
  const st = await api('/api/store');
  const db = st.database;
  const counts = st.counts || {};
  const current = panel('当前数据库', db.format, h('div', { class: 'panel-body' }, h('dl', { class: 'kv' },
    h('dt', { text: '类型' }), h('dd', { text: `${db.format}（schema v${db.schema_version}）` }),
    h('dt', { text: '位置' }), h('dd', { class: 'mono', text: db.location }),
    db.password_env ? h('dt', { text: '密码环境变量' }) : null, db.password_env ? h('dd', { class: 'mono', text: db.password_env }) : null,
    h('dt', { text: '内容' }), h('dd', { text: `Profile ${counts.profiles ?? 0} · 评测 ${counts.jobs ?? 0} · trial ${counts.trials ?? 0} · 请求 ${counts.requests ?? 0} · 文件 ${counts.files ?? 0} · 启动记录 ${counts.runs ?? 0}` }),
    h('dt', { text: '最近导入' }), h('dd', { text: st.last_ingested_at ? when(st.last_ingested_at) : '—' }),
    h('dt', { text: '待重算投影' }), h('dd', { text: String(st.stale_projections) }),
    h('dt', { text: '同步的作业目录' }), h('dd', { class: 'mono', text: (st.jobs_dirs || []).join('\n') || '—' }),
    st.records_dir ? h('dt', { text: '启动记录目录' }) : null, st.records_dir ? h('dd', { class: 'mono', text: st.records_dir }) : null,
    st.config_path ? h('dt', { text: '配置文件' }) : null, st.config_path ? h('dd', { class: 'mono', text: st.config_path }) : null),
));

  const configured = st.configured || { backend: 'sqlite', path: st.default_sqlite || '' };
  let backend = configured.backend === 'postgres' ? 'postgres' : 'sqlite';
  const radio = (value, label) => {
    const input = h('input', { type: 'radio', name: 'backend', value, onchange: () => { backend = value; draw(); } });
    input.checked = backend === value;
    return h('label', {}, input, label);
  };
  const path = h('input', { type: 'text', value: configured.backend === 'sqlite' ? (configured.path || st.default_sqlite || '') : (st.default_sqlite || ''), 'aria-label': 'SQLite 文件路径' });
  const dsn = h('input', { type: 'text', value: configured.dsn || '', placeholder: 'postgresql://bench@db.example:5432/bench', 'aria-label': 'PostgreSQL DSN' });
  const passwordEnv = h('input', { type: 'text', value: configured.password_env || '', placeholder: 'BENCH_PG_PASSWORD', 'aria-label': '密码环境变量' });
  const migrate = h('input', { type: 'checkbox' });
  migrate.checked = true;
  const result = h('div', { class: 'result', role: 'status' });
  const sqliteFields = h('label', { class: 'field' }, h('span', { text: 'SQLite 文件' }), path);
  const pgFields = h('div', { class: 'stack' },
    h('label', { class: 'field' }, h('span', { text: 'PostgreSQL DSN' }), dsn, st.psycopg ? null : h('small', { text: '未安装 psycopg，可在新建页运行一键配置' })),
    h('label', { class: 'field' }, h('span', { text: '密码环境变量（可选）' }), passwordEnv));
  function draw() { sqliteFields.hidden = backend !== 'sqlite'; pgFields.hidden = backend !== 'postgres'; }
  function target() {
    if (backend === 'sqlite') return { backend: 'sqlite', path: path.value.trim() };
    const value = { backend: 'postgres', dsn: dsn.value.trim() };
    if (passwordEnv.value.trim()) value.password_env = passwordEnv.value.trim();
    return value;
  }
  async function act(action, button) {
    button.disabled = true;
    result.className = 'result';
    result.textContent = action === 'test' ? '正在连接…' : (migrate.checked ? '正在迁移并校验数据，数据量大时需要几分钟…' : '正在切换…');
    try {
      const body = await api('/api/store', { action, store: target(), ...(action === 'apply' ? { migrate: migrate.checked } : {}) });
      result.className = 'result ok';
      if (action === 'test') {
        result.textContent = body.exists ? `连接成功：${body.database.format} ${body.database.location}（schema v${body.database.schema_version}）${body.same ? ' · 就是当前数据库' : ''}\n已有：评测 ${body.counts.jobs} · trial ${body.counts.trials} · Profile ${body.counts.profiles ?? 0}` : `可用：${body.message}`;
      } else if (body.unchanged) {
        result.textContent = '目标就是当前数据库，未作改动。';
      } else {
        const tables = body.migrated ? Object.entries(body.migrated.tables || {}).map(([k, v]) => `${k} ${v.verified}`).join(' · ') : '';
        result.textContent = `已切换到 ${body.database.format} ${body.database.location}，已写入工作台配置并立即生效。${tables ? '\n已迁移并校验：' + tables : ''}`;
        setTimeout(render, 800);
      }
    } catch (error) {
      result.className = 'result bad';
      result.textContent = error.message;
    } finally { button.disabled = false; }
  }
  const testBtn = h('button', { type: 'button', class: 'button', onclick: (e) => act('test', e.currentTarget) }, '测试连接');
  const applyBtn = h('button', { type: 'button', class: 'button primary', onclick: (e) => act('apply', e.currentTarget) }, '保存并切换');
  draw();
  const form = st.can_edit ? h('div', { class: 'settings-form' },
    h('div', { class: 'radio-row' }, radio('sqlite', 'SQLite'), radio('postgres', 'PostgreSQL')),
    sqliteFields, pgFields,
    h('label', { class: 'check' }, migrate, '迁移当前数据'),
    h('div', { class: 'header-actions' }, testBtn, applyBtn), result)
    : h('div', { class: 'empty', text: '只读模式' });
  return h('div', {}, current, panel('配置数据库', null, form));
}

// ------------------------------------------------------------ providers
function probeText(p, protocols = {}) {
  if (!p) return h('span', { class: 'na', text: '未探测' });
  if (p.results) return h('div', {}, p.results.map(r => h('div', {},
    h('small', { class: 'muted', text: (protocols[r.protocol] || r.protocol) + ' · ' }), probeText(r, protocols))));
  const detail = p.ok ? `${when(p.at)} · ${p.latency_ms} ms` : (p.error || '') + (p.reply !== undefined ? `（回复：${JSON.stringify(p.reply)}）` : '');
  return h('span', { class: p.ok ? 'probe ok' : 'probe bad', title: `发送 ${p.expected}` + (p.reply !== undefined ? `，回复 ${JSON.stringify(p.reply)}` : '') },
    p.ok ? '探测通过' : '探测失败', h('small', { text: ' ' + detail }));
}

async function renderProviders() {
  state.live = false;
  let list;
  try { list = await api('/api/providers'); } catch (e) {
    return h('div', { class: 'empty', text: e.message || '只读模式' });
  }
  const protocols = list.protocols || {};
  const result = h('div', { class: 'result', role: 'status' });
  const show = (ok, text) => { result.className = 'result ' + (ok ? 'ok' : 'bad'); result.textContent = text; };

  async function probe(button, id, model) {
    button.disabled = true;
    show(true, `正在探测 ${id}/${model}：发送一个随机字符串，等模型原样返回…`);
    try {
      const r = await api('/api/providers/probe', { id, model });
      show(r.ok, r.results ? r.results.map(p => `${protocols[p.protocol]}：${p.ok ? '探测通过' : '探测失败 · ' + p.error}`).join('\n') : r.ok ? `探测通过：${id}/${model} 原样返回了 ${r.expected}（${r.latency_ms} ms）` :
        `探测失败：${id}/${model}，${r.error}${r.reply !== undefined ? `\n发送 ${r.expected}，回复 ${JSON.stringify(r.reply)}` : ''}`);
      setTimeout(render, 600);
    } catch (e) { show(false, e.message); button.disabled = false; }
  }
  async function remove(button, id) {
    if (!confirm(`删除 Provider ${id}？已保存的 API Key 一并删除，已有评测结果不受影响。`)) return;
    button.disabled = true;
    try { await api('/api/providers/remove', { id }); render(); } catch (e) { show(false, e.message); button.disabled = false; }
  }

  const rows = (list.providers || []).flatMap((p) => p.models.map((m, i) => h('tr', {},
    i ? h('td', {}) : h('td', {}, h('strong', { text: p.name }), h('div', { class: 'mono muted', text: p.id })),
    i ? h('td', {}) : h('td', {}, h('div', { class: 'mono', text: p.base_url }), h('small', { class: 'muted', text: `${p.protocol_label} · ${p.auth} · Key ${p.key_hint}` })),
    h('td', { class: 'mono', text: m.name }),
    h('td', {}, probeText(m.probe, protocols)),
    h('td', {}, h('button', { type: 'button', class: 'button', onclick: (e) => probe(e.currentTarget, p.id, m.name) }, '探测'),
      i ? null : h('button', { type: 'button', class: 'button', onclick: (e) => remove(e.currentTarget, p.id) }, '删除')))));
  const table = rows.length ? h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, h('th', {}, 'Provider'), h('th', {}, '地址'), h('th', {}, '模型'), h('th', {}, '探测'), h('th', {}, ''))),
    h('tbody', {}, rows))) : h('div', { class: 'empty', text: '还没有导入 Provider' });

  const id = h('input', { type: 'text', required: true, maxlength: 32, pattern: '[a-z0-9][a-z0-9_\\-]{0,31}', placeholder: 'my-gateway', 'aria-label': 'Provider 标识' });
  const name = h('input', { type: 'text', maxlength: 80, placeholder: '例如：My Gateway', 'aria-label': '显示名称' });
  const baseUrl = h('input', { type: 'url', required: true, placeholder: 'https://api.example.com/v1', 'aria-label': 'Base URL' });
  const protocolInputs = Object.entries(protocols).map(([value, label]) => {
    const input = h('input', { type: 'checkbox', value, 'aria-label': label });
    input.checked = value === 'openai_chat';
    return { input, field: h('label', { class: 'check' }, input, label) };
  });
  const auth = h('select', { 'aria-label': '认证' }, h('option', { value: '' }, '自动（Anthropic 用 x-api-key，其余 Bearer）'),
    h('option', { value: 'bearer' }, 'Authorization: Bearer'), h('option', { value: 'x-api-key' }, 'x-api-key'));
  const key = h('input', { type: 'password', autocomplete: 'off', placeholder: 'sk-…', 'aria-label': 'API Key' });
  const models = h('textarea', { rows: 3, placeholder: '每行一个，例如 glm-5.3\n留空则读取该地址的 /models', 'aria-label': '模型' });
  const replace = h('input', { type: 'checkbox' });
  const probeAfter = h('input', { type: 'checkbox' });
  probeAfter.checked = true;
  const submit = h('button', { type: 'submit', class: 'button primary' }, '导入');
  const form = h('form', { class: 'settings-form' },
    h('div', { class: 'form-row' },
      h('label', { class: 'field' }, h('span', { text: 'Provider 标识' }), id),
      h('label', { class: 'field' }, h('span', { text: '显示名称（可选）' }), name)),
    h('label', { class: 'field' }, h('span', { text: 'Base URL' }), baseUrl),
    h('div', { class: 'field' }, h('span', { text: '支持的协议（可多选）' }),
      protocolInputs.map(p => p.field), h('small', { class: 'muted', text: '模型只列一次；Pi、Codex 使用各自的协议，metacodes 默认使用勾选的第一个协议。' })),
    h('label', { class: 'field' }, h('span', { text: '认证' }), auth),
    h('label', { class: 'field' }, h('span', { text: 'API Key' }), key),
    h('label', { class: 'field' }, h('span', { text: '模型（可选）' }), models),
    h('label', { class: 'check' }, replace, '覆盖同标识的 Provider'),
    h('label', { class: 'check' }, probeAfter, '导入后立即探测第一个模型的所有协议（每种协议真实发送一次请求）'),
    h('div', { class: 'header-actions' }, submit));
  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    submit.disabled = true;
    show(true, models.value.trim() ? '正在导入…' : '正在读取模型列表并导入…');
    const selectedProtocols = protocolInputs.filter(p => p.input.checked).map(p => p.input.value);
    if (!selectedProtocols.length) { show(false, '请至少选择一种协议'); submit.disabled = false; return; }
    const request = { id: id.value.trim(), base_url: baseUrl.value.trim(), protocols: selectedProtocols,
      models: models.value.split(/[\n,]/).map((m) => m.trim()).filter(Boolean), probe: probeAfter.checked };
    if (name.value.trim()) request.name = name.value.trim();
    if (auth.value) request.auth = auth.value;
    if (key.value) request.api_key = key.value;
    if (replace.checked) request.replace = true;
    try {
      const r = await api('/api/providers', request);
      key.value = '';
      const p = r.probe;
      show(!p || p.ok, `已导入 ${r.id}：${r.models.length} 个模型（${r.models.map((m) => m.name).join('、')}）` +
        (p ? (p.results ? '\n' + p.results.map(r => `${protocols[r.protocol]}：${r.ok ? '探测通过' : '探测失败 · ' + r.error}`).join('\n') : p.ok ? `\n探测通过：${p.model} 原样返回了 ${p.expected}` : `\n探测失败：${p.model}，${p.error}${p.reply !== undefined ? `（回复 ${JSON.stringify(p.reply)}）` : ''}`) : ''));
      setTimeout(render, 1200);
    } catch (e) { show(false, e.message); } finally { submit.disabled = false; }
  });
  return h('div', {},
    panel('已导入的 Provider', `${(list.providers || []).length} 个`, h('div', { class: 'panel-body' },
      table, result)),
    panel('导入 Provider', null, form));
}

// ------------------------------------------------------------ monitor
const MONITOR_POINTS = 120;
const DOCKER_USAGE = [['images', '镜像'], ['containers', '容器'], ['volumes', '数据卷'], ['build_cache', '构建缓存']];
function bytes(n) {
  if (n === null || n === undefined) return '—';
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
  let value = n, unit = 0;
  while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit += 1; }
  return (unit && value < 100 ? value.toFixed(1) : Math.round(value)) + ' ' + units[unit];
}
function byteRate(n) { return n === null || n === undefined ? '—' : bytes(n) + '/s'; }
function hitText(rate, hits, total) { return rate === null || rate === undefined ? '暂无请求' : `${pct(rate)}（${int(hits)} / ${int(total)}）`; }
function sparkline(values, label, format, ceiling) {
  const points = values.filter((v) => v !== null && v !== undefined);
  if (points.length < 2) return h('div', { class: 'spark-empty', text: points.length ? '等待下一次采样' : '' });
  const lo = Math.min(...points), hi = Math.max(...points), top = Math.max(ceiling || 0, hi) || 1, w = 120, ht = 28;
  const path = points.map((v, i) => `${(i * w / (points.length - 1)).toFixed(1)},${(ht - 2 - Math.max(0, v) * (ht - 4) / top).toFixed(1)}`).join(' ');
  const text = `${label}：最近 ${points.length} 次采样，最低 ${format(lo)}，最高 ${format(hi)}，当前 ${format(points[points.length - 1])}`;
  return svg('svg', { class: 'spark', viewBox: `0 0 ${w} ${ht}`, role: 'img', 'aria-label': text, preserveAspectRatio: 'none' },
    svg('title', {}, text), svg('polyline', { points: path }));
}
function usageBar(used, total) {
  const share = total ? Math.min(1, used / total) : 0;
  return h('div', { class: 'stack-bar', role: 'img', 'aria-label': `已用 ${pct(share)}` },
    h('span', { class: share >= 0.9 ? 'm-warn' : 'm-used', width: (100 * share) + '%' }));
}
function probeState(probe) {
  if (!probe) return h('span', { class: 'muted', text: '未探测' });
  if (probe.ok) return h('span', { class: 'probe ok', text: `可达 · ${probe.seconds}s` + (probe.status ? ` · HTTP ${probe.status}` : '') });
  return h('span', { class: 'probe bad', text: '不可达' + (probe.error ? ` · ${probe.error}` : '') + (probe.seconds ? ` · ${probe.seconds}s` : '') });
}
function monitorTable(heads, rows, empty) {
  return h('div', { class: 'table-scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, heads.map(([text, numeric]) => h('th', { class: numeric ? 'num' : null, text })))),
    h('tbody', {}, rows.length ? rows : h('tr', {}, h('td', { colspan: heads.length, class: 'empty', text: empty })))));
}
function peerText(peers, totals) {
  const parts = [];
  if (peers.parent) parts.push(`上级 ${peers.parent}（提供 ${int(totals.from_parent)} 次）`);
  if ((peers.siblings || []).length) parts.push(`兄弟 ${peers.siblings.join('、')}（提供 ${int(totals.from_siblings)} 次）`);
  if (peers.serve_port) parts.push(`在 ${peers.serve_port} 端口为其他网关提供 ${int(totals.for_peers)} 次`);
  if (peers.forward_port) parts.push(`在 ${peers.forward_port} 端口为 OpenSandbox 沙箱转发 ${int(totals.for_sandboxes)} 次`);
  const local = Object.keys(peers.local_caches || {}).map((k) => ({ download: '下载缓存', apt: 'apt 缓存' })[k]).filter(Boolean);
  if (local.length) parts.push(`复用本机${local.join('、')}（提供 ${int(totals.from_local_caches)} 次）`);
  return parts.join(' · ') || '独立运行（未命中直接回源）';
}
function cacheState(cache, setup) {
  if (cache.error) return h('span', { class: 'probe bad', text: '读取失败：' + cache.error });
  if (cache.answering) return h('span', { class: 'probe ok', text: '运行中' });
  if (cache.configured) return h('span', { class: 'probe bad', text: '已配置，但没有响应（' + setup + '）' });
  return h('span', { class: 'muted', text: '未启用' });
}
function monitorHistory(m) {
  const all = state.monitorHistory || (state.monitorHistory = {});
  const series = all[m.executor.name] || (all[m.executor.name] = []);
  if (m.error || (series.length && series[series.length - 1].at === m.collected_at)) return series;
  const load = m.load || {}, memory = load.memory || {};
  const wire = (m.network.interfaces || []).filter((i) => i.physical);
  const sum = (key) => wire.length && wire.every((i) => i[key] !== null) ? wire.reduce((acc, i) => acc + i[key], 0) : null;
  series.push({ at: m.collected_at, cpu: load.cpu_busy_percent ?? null, load: load.average ? load.average[0] : null,
    memory: memory.total && memory.available !== null && memory.available !== undefined ? 100 * (1 - memory.available / memory.total) : null,
    rx: sum('rx_rate'), tx: sum('tx_rate') });
  if (series.length > MONITOR_POINTS) series.splice(0, series.length - MONITOR_POINTS);
  return series;
}
function loadPanel(m, series) {
  const load = m.load || {}, memory = load.memory || {}, last = series[series.length - 1] || {};
  const percent = (v) => v.toFixed(1) + '%';
  const cards = h('div', { class: 'metrics' },
    metric('CPU 占用', load.cpu_busy_percent === null || load.cpu_busy_percent === undefined ? '—' : percent(load.cpu_busy_percent), `${load.cpus ?? '—'} 核 · 采样 1 秒 · 曲线满刻度 100%`, true,
      sparkline(series.map((p) => p.cpu), 'CPU 占用', percent, 100)),
    metric('负载（1 分钟）', load.average ? load.average[0].toFixed(2) : '—', load.average ? `5 分钟 ${load.average[1].toFixed(2)} · 15 分钟 ${load.average[2].toFixed(2)} · 曲线满刻度 = 核数` : null, false,
      sparkline(series.map((p) => p.load), '1 分钟负载', (v) => v.toFixed(2), load.cpus)),
    metric('内存已用', last.memory === null || last.memory === undefined ? '—' : percent(last.memory), memory.total ? `可用 ${bytes(memory.available)} / 共 ${bytes(memory.total)}` : null, false,
      sparkline(series.map((p) => p.memory), '内存已用', percent, 100)),
    metric('交换分区已用', memory.swap_total ? bytes(memory.swap_total - memory.swap_free) : '—', memory.swap_total ? `共 ${bytes(memory.swap_total)}` : null),
    metric('已运行', dur(load.uptime_seconds)));
  const disks = monitorTable([['路径'], ['已用', true], ['可用', true], ['总量', true], ['占用']],
    (m.disks || []).map((d) => h('tr', {}, h('td', { class: 'mono wrap', text: d.paths.join('\n') }), h('td', { class: 'num', text: bytes(d.used) }),
      h('td', { class: 'num', text: bytes(d.free) }), h('td', { class: 'num', text: bytes(d.total) }), h('td', {}, usageBar(d.used, d.total)))), '没有读到磁盘信息');
  return panel('机器负载', [m.host, m.os].filter(Boolean).join(' · '), h('div', {}, h('div', { class: 'panel-body' }, cards), disks));
}
function networkPanel(m, series) {
  const all = m.network.interfaces || [];
  const wire = all.filter((i) => i.physical), virtual = all.filter((i) => !i.physical);
  const last = series[series.length - 1] || {};
  const cards = h('div', { class: 'metrics' },
    metric('下行', byteRate(last.rx ?? null), '物理网卡合计', true, sparkline(series.map((p) => p.rx), '下行速率', byteRate)),
    metric('上行', byteRate(last.tx ?? null), '物理网卡合计', false, sparkline(series.map((p) => p.tx), '上行速率', byteRate)));
  const row = (i) => h('tr', {}, h('td', { class: 'mono', text: i.name }), h('td', { class: 'num', text: byteRate(i.rx_rate) }), h('td', { class: 'num', text: byteRate(i.tx_rate) }),
    h('td', { class: 'num', text: bytes(i.rx_bytes) }), h('td', { class: 'num', text: bytes(i.tx_bytes) }));
  const heads = [['网卡'], ['下行', true], ['上行', true], ['累计接收', true], ['累计发送', true]];
  const targets = monitorTable([['源站'], ['探测地址'], ['状态']],
    (m.network.targets || []).filter((t) => !t.setting).map((t) => h('tr', {}, h('td', { text: t.label }), h('td', { class: 'mono', text: t.url }), h('td', {}, probeState(t.probe)))), '没有可探测的地址');
  return panel('网络', m.network.targets_checked_at ? `源站和镜像源的连通性每分钟探测一次 · 上次 ${when(m.network.targets_checked_at)}` : null, h('div', {},
    h('div', { class: 'panel-body' }, cards),
    monitorTable(heads, wire.map(row), all.length ? '没有物理网卡' : '这台机器没有 /proc/net/dev（非 Linux）'),
    virtual.length ? h('details', { class: 'reason monitor-more', 'data-key': 'monitor-virtual' }, h('summary', { text: `Docker 网桥和容器网卡 ${virtual.length} 个` }), monitorTable(heads, virtual.map(row), '')) : null,
    targets));
}
const MIRROR_EFFECTS = { next_run: '下一次评测开始生效', next_setup: '下次一键配置安装 Harbor 时使用', setup: '重新配置后生效' };
const MIRROR_HINTS = { url: 'http(s):// 地址，留空表示不用', urls: '多个地址用空格分开，留空表示不用', host: '镜像仓库主机名，如 ghcr.nju.edu.cn' };
function mirrorText(row) { return row.kind === 'urls' ? (row.value || []).join(' ') : row.value || ''; }
function mirrorEffect(row) {
  if (row.setting === 'docker_mirrors') return MIRROR_EFFECTS.setup + '（写入 Docker daemon 并 reload，只追加不删除）';
  if (row.cached) return MIRROR_EFFECTS.next_run + '；下载缓存' + MIRROR_EFFECTS.setup + '，此前这一类直接走镜像源';
  return MIRROR_EFFECTS[row.effect] || '';
}
function mirrorChanges(rows, values, saved) {
  return Object.fromEntries(rows.filter((r) => values[r.setting] !== saved[r.setting]).map((r) => [r.setting, values[r.setting]]));
}
function mirrorDraftLeft(draft, submitted) {
  return Object.fromEntries(Object.entries(draft || {}).filter(([key, value]) => submitted[key] !== value));
}
function mirrorPayload(rows, changes) {
  const settings = {};
  for (const row of rows) {
    if (!(row.setting in changes)) continue;
    const value = changes[row.setting];
    if (row.setting.startsWith('container_mirrors.')) {
      settings.container_mirrors = settings.container_mirrors || {};
      settings.container_mirrors[row.setting.slice('container_mirrors.'.length)] = value || null;
    } else if (row.kind === 'urls') settings[row.setting] = value.split(/[\s,]+/).filter(Boolean);
    else settings[row.setting] = row.kind === 'bool' ? value : value || null;
  }
  return settings;
}
function mirrorsPanel(m) {
  const name = m.executor.name;
  const rows = m.mirrors.settings || [];
  const daemon = (m.docker && m.docker.registry_mirrors) || [];
  const egress = typeof m.mirrors.egress === 'string' ? ({ direct: '直连（执行机器自己的网络）', workbench: '经工作台出网' }[m.mirrors.egress] || m.mirrors.egress) : '站点代理 ' + (m.mirrors.egress.proxy || '');
  const facts = h('div', { class: 'panel-body' }, h('dl', { class: 'kv' },
    h('dt', { text: '容器出网' }), h('dd', { text: egress }),
    h('dt', { text: 'Docker daemon 的 registry-mirrors' }), h('dd', { class: 'mono', text: m.error ? '未探测' : daemon.length ? daemon.join('\n') : '未配置（Docker Hub 直连）' })));
  if (!m.mirrors.editable) return panel('镜像源', '镜像源只在 SSH 执行机器上配置', h('div', {}, facts));
  const saved = Object.fromEntries(rows.map((r) => [r.setting, r.kind === 'bool' ? !!r.value : mirrorText(r)]));
  const drafts = state.mirrorDrafts || (state.mirrorDrafts = {});
  const notes = state.mirrorNotes || (state.mirrorNotes = {});
  const values = { ...saved, ...(drafts[name] || {}) };
  const feedback = h('span', { class: 'muted', role: 'status', text: notes[name] || '' });
  const save = h('button', { type: 'submit', class: 'button primary', text: '保存' });
  const undo = h('button', { type: 'button', class: 'button', text: '还原' });
  const sync = () => {
    const changes = mirrorChanges(rows, values, saved);
    const dirty = Object.keys(changes).length > 0;
    save.disabled = !dirty;
    undo.disabled = !dirty;
    state.editing = dirty;
    if (dirty) drafts[name] = changes; else delete drafts[name];
  };
  const edited = () => { delete notes[name]; feedback.textContent = ''; sync(); };
  const field = (r) => {
    if (r.kind === 'bool') {
      const box = h('input', { type: 'checkbox', 'aria-label': r.label });
      box.checked = values[r.setting];
      box.addEventListener('change', () => { values[r.setting] = box.checked; edited(); });
      return h('label', { class: 'check' }, box, '开启');
    }
    const input = h('input', { type: 'text', class: 'mirror-input mono', value: values[r.setting], placeholder: MIRROR_HINTS[r.kind],
      'aria-label': r.setting, spellcheck: 'false', autocomplete: 'off' });
    input.addEventListener('input', () => { values[r.setting] = input.value.trim(); edited(); });
    return input;
  };
  const status = (r) => {
    const probes = (r.probes || []).filter(Boolean);
    const parts = probes.map((probe) => h('div', {}, probeState(probe)));
    if (r.pending) parts.push(h('div', { class: 'flag', text: '需要重新配置：' + r.pending }));
    if (!parts.length) return h('span', { class: 'muted', text: r.kind === 'bool' ? (r.value ? '已开启' : '未开启') : mirrorText(r) ? '未探测' : '未配置' });
    return parts;
  };
  const table = monitorTable([['范围'], ['类型'], ['配置项'], ['地址'], ['生效'], ['状态']],
    rows.map((r) => h('tr', {}, h('td', { text: r.scope }), h('td', { text: r.label }), h('td', { class: 'mono', text: r.setting }),
      h('td', {}, field(r)), h('td', { class: 'muted', text: mirrorEffect(r) }), h('td', {}, status(r)))), '没有可配置的镜像源');
  const form = h('form', { class: 'mirror-form' }, table, h('div', { class: 'panel-body mirror-actions' }, save, undo, feedback));
  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    const controls = [...form.querySelectorAll('input, button')];
    for (const control of controls) control.disabled = true;
    feedback.textContent = '正在保存并探测新地址…';
    const submitted = mirrorChanges(rows, values, saved);
    try {
      await api('/api/monitor/mirrors', { executor: name, settings: mirrorPayload(rows, submitted) });
      const left = mirrorDraftLeft(drafts[name], submitted);
      if (Object.keys(left).length) drafts[name] = left; else delete drafts[name];
      notes[name] = '已保存到 workbench.json（保存前的版本在 backups/ 里）';
      if (form.isConnected) { state.editing = false; render(); }
    } catch (error) {
      notes[name] = '没有保存：' + error.message;
      if (!form.isConnected) return;
      for (const control of controls) control.disabled = false;
      sync();
      feedback.textContent = notes[name];
    }
  });
  undo.addEventListener('click', () => { delete drafts[name]; delete notes[name]; state.editing = false; render(); });
  const pending = m.mirrors.pending || [];
  const blocked = m.setup_running ? '一键配置正在进行' : m.busy ? '有评测在运行，结束后才能重新配置' : '';
  const rerun = h('button', { type: 'button', class: 'button', text: '重新配置', disabled: !!blocked });
  const rerunNote = h('span', { class: 'muted', role: 'status', text: blocked });
  rerun.addEventListener('click', async () => {
    rerun.disabled = true;
    try {
      await api('/api/setup', { executor: name, dry_run: false });
      state.executor = name;
      state.setupWatch = true;
      openRunDialog();
    } catch (error) { rerunNote.textContent = error.message; rerun.disabled = false; }
  });
  const todo = pending.length ? h('div', { class: 'panel-body' }, h('div', { class: 'callout mirror-pending' },
    h('div', { text: '需要重新配置才生效：' + pending.map((x) => `${x.title}（${x.reason}）`).join('；') }),
    h('div', { class: 'mirror-actions' }, rerun, rerunNote))) : null;
  const note = m.error ? '执行机器没有连上，状态未探测；设置仍可修改' : '在这里修改，保存到 workbench.json 的执行机器条目；正在运行的评测不受影响';
  const node = panel('镜像源', note, h('div', {}, facts, form, todo));
  sync();
  return node;
}
function dockerPanel(m) {
  const d = m.docker || {};
  if (d.error) return panel('Docker', null, h('div', { class: 'empty', text: '读取失败：' + d.error }));
  const usage = d.usage || {};
  return panel('Docker', `${d.version} · ${d.driver || '—'}` + (d.usage_checked_at ? ` · 占用每 10 分钟统计一次，上次 ${when(d.usage_checked_at)}` : ''), h('div', {},
    h('div', { class: 'panel-body' }, h('dl', { class: 'kv' },
      h('dt', { text: '数据目录' }), h('dd', { class: 'mono', text: d.root || '—' }),
      h('dt', { text: '容器' }), h('dd', { text: `运行中 ${d.containers_running ?? '—'} · 共 ${d.containers_total ?? '—'}` }),
      h('dt', { text: '拉镜像' }), h('dd', { class: 'mono', text: d.https_proxy ? '经代理 ' + d.https_proxy : '直连（或镜像加速）' }),
      d.usage_error ? h('dt', { text: '占用统计' }) : null, d.usage_error ? h('dd', { class: 'flag', text: '读取失败：' + d.usage_error }) : null)),
    monitorTable([['类型'], ['数量', true], ['使用中', true], ['占用', true], ['可回收', true]],
      DOCKER_USAGE.filter(([k]) => usage[k]).map(([k, label]) => h('tr', {}, h('td', { text: label }), h('td', { class: 'num', text: int(usage[k].count) }), h('td', { class: 'num', text: int(usage[k].active) }),
        h('td', { class: 'num', text: bytes(usage[k].bytes) }), h('td', { class: 'num', text: bytes(usage[k].reclaimable_bytes) }))), '没有读到占用统计')));
}
function cachesPanel(m) {
  const { apt = {}, download = {}, gateway = {}, images = {} } = m.caches || {};
  const setup = `运行 metacodes-bench setup --executor ${m.executor.name}`;
  const aptBody = apt.answering ? h('dl', { class: 'kv' },
    h('dt', { text: '命中率' }), h('dd', { text: hitText(apt.hit_rate, apt.hits, apt.requests) + (apt.log_truncated ? '（只统计了日志的最后 64 MiB）' : '') }),
    h('dt', { text: '未命中（回源）' }), h('dd', { text: `${int(apt.misses)} 次 · 错误 ${int(apt.errors)} 次` }),
    h('dt', { text: '流量' }), h('dd', { text: `提供 ${bytes(apt.bytes_served)} · 回源下载 ${bytes(apt.bytes_fetched)}` }),
    h('dt', { text: '回源地址' }), h('dd', { class: 'mono', text: apt.upstream || '各软件源自己的地址' })) : null;
  const routes = Object.entries(download.routes || {});
  const totals = download.totals || {};
  const downloadBody = download.answering ? h('div', {}, h('dl', { class: 'kv' },
    h('dt', { text: '命中率' }), h('dd', { text: hitText(totals.hit_rate, totals.hits, totals.requests) }),
    h('dt', { text: '流量' }), h('dd', { text: `缓存提供 ${bytes(totals.bytes_cached)} · 回源下载 ${bytes(totals.bytes_fetched)}` }),
    h('dt', { text: '占用' }), h('dd', { text: `${int(download.entries)} 个文件 · ${bytes(download.disk_bytes)}` + (download.started_at ? ` · 启动于 ${when(download.started_at)}` : '') })),
    monitorTable([['类型'], ['回源地址'], ['请求', true], ['命中率', true], ['未命中', true], ['过期仍提供', true], ['错误', true], ['缓存提供', true], ['回源下载', true]],
      routes.map(([kind, r]) => h('tr', {}, h('td', { text: kind }), h('td', { class: 'mono', text: r.upstream || '—' }), h('td', { class: 'num', text: int(r.requests) }), h('td', { class: 'num', text: r.hit_rate === null ? '—' : pct(r.hit_rate) }),
        h('td', { class: 'num', text: int(r.misses) }), h('td', { class: 'num', text: int(r.stale) }), h('td', { class: 'num', text: int(r.errors) }), h('td', { class: 'num', text: bytes(r.bytes_cached) }), h('td', { class: 'num', text: bytes(r.bytes_fetched) }))), '还没有请求')) : null;
  const domains = Object.entries(gateway.domains || {}).sort(([, a], [, b]) => (b.requests || 0) - (a.requests || 0));
  const gatewayTotals = gateway.totals || {};
  const gatewayBody = gateway.answering ? h('div', {}, h('dl', { class: 'kv' },
    h('dt', { text: '命中率' }), h('dd', { text: hitText(gatewayTotals.hit_rate, gatewayTotals.hits, gatewayTotals.cacheable) + ' · 只算解密缓存的域名' }),
    h('dt', { text: '流量' }), h('dd', { text: `缓存提供 ${bytes(gatewayTotals.bytes_cached)} · 回源下载 ${bytes(gatewayTotals.bytes_fetched)} · 透传 ${int(gatewayTotals.tunnels)} 个连接` }),
    h('dt', { text: '解密缓存' }), h('dd', { class: 'mono', text: (gateway.cached_domains || []).join(' ') || '—' }),
    h('dt', { text: '上下级' }), h('dd', { text: peerText(gateway.peers || {}, gatewayTotals) }),
    gateway.started_at ? h('dt', { text: '启动于' }) : null, gateway.started_at ? h('dd', { text: when(gateway.started_at) }) : null),
    monitorTable([['域名'], ['请求', true], ['命中率', true], ['命中', true], ['未命中', true], ['本机缓存提供', true], ['兄弟提供', true], ['上级提供', true], ['透传', true], ['错误', true], ['缓存提供', true], ['回源下载', true]],
      domains.map(([domain, r]) => h('tr', {}, h('td', { class: 'mono', text: domain }), h('td', { class: 'num', text: int(r.requests) }), h('td', { class: 'num', text: r.hit_rate === null ? '—' : pct(r.hit_rate) }),
        h('td', { class: 'num', text: int(r.hits) }), h('td', { class: 'num', text: int(r.misses) }), h('td', { class: 'num', text: int(r.from_local_caches) }), h('td', { class: 'num', text: int(r.from_siblings) }), h('td', { class: 'num', text: int(r.from_parent) }), h('td', { class: 'num', text: int(r.tunnels) }), h('td', { class: 'num', text: int(r.errors) }),
        h('td', { class: 'num', text: bytes(r.bytes_cached) }), h('td', { class: 'num', text: bytes(r.bytes_fetched) }))), '还没有请求')) : null;
  const prepared = (images.hits || 0) + (images.misses || 0) + (images.failed || 0);
  const imagesBody = images.error ? h('span', { class: 'probe bad', text: '读取失败：' + images.error }) : !images.trials ? h('span', { class: 'muted', text: '暂无数据（还没有评测记录题目的准备过程）' }) : h('dl', { class: 'kv' },
    h('dt', { text: '命中率' }), h('dd', { text: prepared ? hitText(images.hit_rate, images.hits, (images.hits || 0) + (images.misses || 0)) : '暂无镜像准备记录' }),
    h('dt', { text: '未命中' }), h('dd', { text: `拉取 ${int(images.pulled)} 个（${dur(images.pull_seconds)}） · 构建 ${int(images.built)} 个（${dur(images.build_seconds)}） · 失败 ${int(images.failed)} 个` }),
    h('dt', { text: '现在' }), h('dd', { text: `排队 ${int(images.queued)} · 准备中 ${int(images.preparing)}（含已排到、占着名额继续准备的） · 已就绪等待 ${int(images.ready)} · 准备失败等待 ${int(images.unprepared || 0)}` }),
    h('dt', { text: '统计范围' }), h('dd', { text: `最近 ${int(images.trials)} 次 trial 的准备记录` }));
  const block = (title, note, stateNode, body) => h('div', { class: 'cache-block' }, h('h3', {}, title, h('small', { text: note })), stateNode, body);
  return panel('缓存', '先查缓存，未命中才回源', h('div', { class: 'panel-body cache-blocks' },
    block('apt 缓存', '任务容器里的 apt-get，apt-cacher-ng', cacheState(apt, setup), aptBody),
    block('下载缓存', 'pip / uv / npm / go / conda / rustup / GitHub Releases', cacheState(download, setup), downloadBody),
    block('缓存网关', '任务容器的全部出站流量：指定域名解密缓存，其余原样透传', cacheState(gateway, setup), gatewayBody),
    block('镜像', 'Docker 本地镜像库：已有就不拉取', null, imagesBody)));
}
async function renderMonitor(name) {
  state.live = true;
  state.poll = true;
  navCurrent('monitor');
  $('#title').textContent = '监控';
  crumbs([{ text: 'Profiles', href: '#/' }, { text: '执行机器的负载、网络、镜像源、Docker 和缓存' }]);
  let m;
  try { m = await api('/api/monitor' + (name ? '?executor=' + encodeURIComponent(name) : '')); } catch (e) {
    return h('div', { class: 'empty', text: e.message || '只读模式' });
  }
  const picker = h('select', { 'aria-label': '执行机器', onchange: (e) => { location.hash = '#/monitor/' + encodeURIComponent(e.target.value); } },
    (m.executors || []).map((e) => { const o = h('option', { value: e.name, text: e.label }); o.selected = e.name === m.executor.name; return o; }));
  const scope = h('div', { class: 'scope' }, h('span', { text: '执行机器' }), picker,
    m.collected_at ? h('span', { class: 'meta', text: '采集于 ' + new Date(m.collected_at).toLocaleTimeString('zh-CN', { hour12: false }) }) : null);
  if (m.error) return h('div', { class: 'stack monitor' }, scope, h('div', { class: 'callout', text: `无法采集 ${m.executor.label}：${m.error}` }),
    m.mirrors ? mirrorsPanel(m) : null);
  const series = monitorHistory(m);
  return h('div', { class: 'stack monitor' }, scope, loadPanel(m, series), networkPanel(m, series), mirrorsPanel(m), dockerPanel(m), cachesPanel(m));
}

// ------------------------------------------------------------ refresh loop
function editing() { return Boolean(document.querySelector('.run-dialog[open]') || document.querySelector('.schedule-bar.open') || state.editing); }
function tick() {
  const label = $('#countdown');
  if (document.hidden) return;
  if (editing()) { label.textContent = '编辑中'; return; }
  if (!state.auto) { label.textContent = state.live ? '已暂停' : '无运行中'; return; }
  if (!state.live) {
    label.textContent = '无运行中';
    if (!state.poll && state.watchChanges && state.stale && !state.busy) { state.stale = false; render(); }
    return;
  }
  if (!state.poll) {
    label.textContent = state.changes?.readyState === EventSource.OPEN ? '实时' : '连接中';
    if (state.stale && !state.busy) { state.stale = false; render(); }
    return;
  }
  state.countdown -= 1;
  label.textContent = state.countdown + 's';
  if (state.countdown <= 0) { state.countdown = POLL_S; render(); }
}
function watchChanges() {
  if (document.hidden) {
    state.changes?.close();
    state.changes = null;
    return;
  }
  if (state.changes) return;
  const source = new EventSource('/api/changes');
  let opened = false;
  source.onopen = () => { if (opened) state.stale = true; opened = true; };
  source.onmessage = () => { state.stale = true; };
  state.changes = source;
}
document.addEventListener('DOMContentLoaded', () => {
  $('#create-run').addEventListener('click', openRunDialog);
  const pricePicker = $('#price-schedule');
  if (pricePicker) {
    pricePicker.addEventListener('change', (e) => {
      if (e.currentTarget.dataset.mode === 'board') state.boardPriceSchedule = e.currentTarget.value;
      else state.priceSchedule = e.currentTarget.value;
      render();
    });
  }
  $('#refresh').addEventListener('click', () => { state.countdown = POLL_S; render(); });
  $('#auto').addEventListener('click', (e) => { state.auto = !state.auto; e.currentTarget.setAttribute('aria-pressed', String(state.auto)); tick(); });
  window.addEventListener('hashchange', (event) => {
    const dialog = document.querySelector('.run-dialog[open]');
    if (dialog && dialog.ariaBusy !== 'true') {
      if (new URL(event.newURL).hash.startsWith('#/settings/')) {
        state.savedRun = { url: event.oldURL, runDraft: state.runDraft, taskWanted: state.taskWanted,
          suitePick: state.suitePick, pickBundle: state.pickBundle, executor: state.executor };
      }
      clearRunDraft();
      dialog.close('navigation');
    }
    if (!dialog && state.savedRun?.url === event.newURL) {
      const { url, ...draft } = state.savedRun;
      state.savedRun = null;
      Object.assign(state, draft);
      openRunDialog();
    }
    state.countdown = POLL_S;
    window.scrollTo(0, 0);
    render();
  });
  document.addEventListener('visibilitychange', () => {
    watchChanges();
    if (!document.hidden) { state.stale = false; state.countdown = POLL_S; render(); }
  });
  watchChanges();
  render();
  state.timer = setInterval(tick, 1000);
});
