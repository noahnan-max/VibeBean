import { test } from 'node:test';
import assert from 'node:assert/strict';
import { buildBeanCard, cardEnvelopeBytes, cleanMarkdownArtifacts } from '../src/feishu-card.mjs';
import { command, device } from './helpers.mjs';

const ids = { deviceId: device.deviceId, commandId: command };
const approvalUrl = 'https://applink.feishu.cn/client/mini_program/open?appId=cli_9cb844403dbb9108';

function buttons(card) {
  const bar = card.body.elements.find(el => el.columns?.[0].elements?.[0].tag === 'button');
  assert.equal(bar.tag, 'column_set');
  assert.equal(bar.flex_mode, 'none');
  assert.equal(bar.horizontal_spacing, '8px');
  return bar.columns.map(col => {
    assert.equal(col.tag, 'column');
    assert.equal(col.width, 'weighted');
    assert.equal(col.weight, 1);
    assert.equal(col.elements.length, 1);
    const [button] = col.elements;
    assert.equal(button.tag, 'button');
    assert.equal(button.size, 'small');
    assert.equal(button.width, 'fill');
    return button;
  });
}

test('progress, cancelled and retry cards share the safe transcript, Beijing timestamp and size limits', () => {
  const input = { ...ids, transcript: '查日程和待办 token=sensitive /Users/example/audio ' + '"📆'.repeat(12000),
    reply: '不应展示的结果', recordedAt: Date.parse('2026-12-14T04:39:00Z') };
  const progress = buildBeanCard({ ...input, kind: 'progress',
    actionState: { failed: true, refreshing: true, todoState: 'unknown', statusNote: '旧提示' } });
  const cancelled = buildBeanCard({ ...input, kind: 'cancelled',
    actionState: { failed: true, refreshing: true, todoState: 'unknown', statusNote: '旧提示' } });
  const failed = buildBeanCard({ ...input, actionState: { failed: true,
    failureReason: '查询超时，请稍后再试。 token=sensitive /Users/example/job ' + '"'.repeat(30_000) } });
  for (const { card, json } of [progress, failed, cancelled]) {
    assert.equal(card.schema, '2.0');
    assert.equal(card.config.enable_forward, false);
    assert.equal(card.config.update_multi, true);
    assert.equal(card.header.subtitle.content, '录音豆 · 12-14 12:39（北京时间）');
    const [block] = card.body.elements;
    assert.equal(block.background_style, 'j-surface');
    assert.equal(block.columns[0].elements[0].text.content, '你的语音指令');
    assert.match(block.columns[0].elements[1].text.content, /^查日程和待办 〔已隐藏〕 〔本地位置〕/);
    assert.equal(card.body.elements.at(-1).text.text_color, 'j-muted');
    assert.doesNotMatch(json, /不应展示|sensitive|\/Users|旧提示|"table"|"text_size":"kpi_num"/);
    assert.ok(Buffer.byteLength(json) <= 24_000 && cardEnvelopeBytes(json) <= 28_000);
  }
  assert.equal(progress.card.header.template, 'grey');
  assert.equal(progress.card.header.icon.token, 'calendar_colorful');
  assert.equal(progress.card.header.title.content, '日程与待办 · 查询中');
  assert.deepEqual(progress.card.header.text_tag_list, [
    { tag: 'text_tag', text: { tag: 'plain_text', content: '查询中' }, color: 'blue' },
  ]);
  assert.equal(progress.card.body.elements[1].content, '已收到你的语音指令，Frank 正在查证资料，完成后会自动原地更新这张卡片。');
  assert.equal(progress.card.body.elements.at(-1).text.content, '复杂查询可能需要 30–120 秒，无需重复发送');
  assert.doesNotMatch(progress.json, /"button"|callback|open_url|核对待办/);
  assert.equal(cancelled.card.header.template, 'grey');
  assert.equal(cancelled.card.header.title.content, '本次查询已取消');
  assert.deepEqual(cancelled.card.header.text_tag_list, [
    { tag: 'text_tag', text: { tag: 'plain_text', content: '已取消' }, color: 'neutral' },
  ]);
  assert.equal(cancelled.card.body.elements[1].content, '你已取消这次语音查询。');
  assert.doesNotMatch(cancelled.json, /"button"|callback|open_url|核对待办|查询中/);
  assert.equal(buildBeanCard({ kind: 'progress', transcript: '查天气' }).card.header.title.content, 'Frank 正在查询');
  assert.equal(failed.card.header.template, 'orange');
  assert.equal(failed.card.header.icon.token, 'warning_outlined');
  assert.equal(failed.card.header.title.content, '本次查询未完成');
  assert.deepEqual(failed.card.header.text_tag_list, [
    { tag: 'text_tag', text: { tag: 'plain_text', content: '可重试' }, color: 'orange' },
  ]);
  assert.match(failed.card.body.elements[1].content, /^查询超时，请稍后再试/);
  const row = buttons(failed.card);
  assert.deepEqual(row.map(b => [b.text.content, b.type]), [
    ['重新查最新', 'primary_filled'], ['转为待办', 'default'], ['打开日历', 'default'],
  ]);
  assert.deepEqual(row.slice(0, 2).map(b => b.behaviors[0].value.action), ['refresh', 'create_todo']);
  assert.equal(buildBeanCard({ ...ids, reply: '' }), null);
});

test('only keyed replies have callbacks, with client-only links selected by title', () => {
  for (const [transcript, label, url] of [
    ['明天有哪些会议和待办', '打开日历', 'https://applink.feishu.cn/client/calendar/open'],
    ['查日程', '打开日历', 'https://applink.feishu.cn/client/calendar/open'],
    ['在办任务', '打开任务', 'https://applink.feishu.cn/client/todo/open'],
    ['请假进度', '打开审批', approvalUrl],
    ['查天气'],
  ]) {
    const { card } = buildBeanCard({ ...ids, transcript, reply: '查询结果' });
    const row = buttons(card);
    assert.equal(card.body.elements.at(-2).columns[0].elements[0], row[0]);
    assert.equal(row.length, label ? 3 : 2);
    for (const [i, action] of ['refresh', 'create_todo'].entries()) {
      assert.equal(row[i].type, i === 0 ? 'primary_filled' : 'default');
      assert.equal(row[i].text.content, i === 0 ? '重新查最新' : '转为待办');
      assert.equal(row[i].name, 'frank_bean_card_' + action);
      assert.deepEqual(row[i].behaviors, [{ type: 'callback', value: {
        namespace: 'frank_bean_card', action, device_id: ids.deviceId, command_id: ids.commandId,
      } }]);
    }
    if (label) {
      assert.equal(row[2].type, 'default');
      assert.equal(row[2].text.content, label);
      assert.deepEqual(row[2].behaviors, [{ type: 'open_url', default_url: url }]);
    }
  }
  for (const missing of [{ deviceId: '' }, { commandId: ' ' }, { commandId: undefined }, { kind: 'other' }]) {
    const { json } = buildBeanCard({ ...ids, ...missing, transcript: '天气', reply: '晴' });
    assert.doesNotMatch(json, /callback|frank_bean_card/);
  }
});

test('busy states, muted sanitized notes and AppLink validation survive a long folded reply', () => {
  const input = { ...ids, transcript: '看任务', reply: '概览\n\n' + '参考内容'.repeat(200) };
  const { card, json } = buildBeanCard({ ...input, actionState: {
    refreshing: true, creatingTodo: true, statusNote: '已保留原结果 token=test-only /Users/example/private',
  } });
  assert.deepEqual(card.header.text_tag_list, [
    { tag: 'text_tag', text: { tag: 'plain_text', content: '刷新中' }, color: 'blue' },
  ]);
  const [refresh, todo, link] = buttons(card);
  assert.equal(refresh.text.content, '正在刷新…');
  assert.equal(todo.text.content, '创建待办中…');
  assert.ok(refresh.disabled && todo.disabled);
  assert.equal(link.behaviors[0].type, 'open_url');
  assert.doesNotMatch(json, /test-only|\/Users|callback/);
  const elements = card.body.elements;
  assert.equal(elements.at(-4).tag, 'collapsible_panel');
  assert.equal(elements.at(-3).columns[0].elements[0], refresh);
  assert.equal(elements.at(-2).text.text_size, 'caption');
  assert.equal(elements.at(-2).text.text_color, 'j-muted');
  assert.match(elements.at(-2).text.content, /已保留原结果/);
  for (const domain of ['feishu.cn', 'larkoffice.com', 'larksuite.com']) {
    const taskUrl = 'https://applink.' + domain + '/client/todo/detail?guid=example';
    const view = buttons(buildBeanCard({ ...input, actionState: { taskUrl, creatingTodo: true } }).card)[1];
    assert.equal(view.type, 'default');
    assert.equal(view.text.content, '查看待办');
    assert.deepEqual(view.behaviors, [{ type: 'open_url', default_url: taskUrl }]);
    assert.equal(view.name, undefined);
  }
  for (const taskUrl of ['https://applink.feishu.cn.example.org/client/todo/detail',
    'https://applink.feishu.cn@example.org/client/todo/detail', 'https://example.org@applink.feishu.cn/client/todo/open',
    'https://applink.feishu.cn:8080/client/todo/open', 'http://applink.feishu.cn/client/todo/open',
    'https://applink.feishu.cn/client/todo/open\n', 'javascript:alert(1)', null, {}]) {
    const button = buttons(buildBeanCard({ ...input, actionState: { taskUrl } }).card)[1];
    assert.equal(button.text.content, '转为待办');
    assert.equal(button.behaviors[0].type, 'callback');
  }
});

test('unknown todo opens only the task list and keeps the verification warning on every render', () => {
  const input = { ...ids, transcript: '查日程', reply: '结果' };
  const warning = '待办创建状态尚未确认，请先到飞书任务核对，避免重复创建。';
  for (const taskUrl of [null, 'https://applink.feishu.cn/client/calendar/open', 'https://example.org/']) {
    const { card, json } = buildBeanCard({ ...input, actionState: {
      todoState: 'unknown', taskUrl, creatingTodo: true, statusNote: '本次刷新失败',
    } });
    const todo = buttons(card)[1];
    assert.equal(todo.text.content, '核对待办');
    assert.deepEqual(todo.behaviors, [{ type: 'open_url', default_url: 'https://applink.feishu.cn/client/todo/open' }]);
    assert.equal(todo.disabled, undefined);
    assert.doesNotMatch(json, /create_todo|转为待办/);
    assert.equal(json.split(warning).length, 2);
  }
  const taskUrl = 'https://applink.feishu.cn/client/task/detail?guid=old';
  const { card, json } = buildBeanCard({ ...input, actionState: { todoState: 'unknown', taskUrl } });
  assert.equal(buttons(card)[1].text.content, '查看待办');
  assert.equal(buttons(card)[1].behaviors[0].default_url, taskUrl);
  assert.ok(!json.includes(warning));
});

test('confirmation cards ignore action state and only link to approvals mentioned in the transcript', () => {
  for (const transcript of ['同意审批', '发送消息']) {
    const { card, json } = buildBeanCard({ ...ids, kind: 'confirmation', riskLevel: 'R4', transcript,
      reply: '审批', actionState: { refreshing: true, creatingTodo: true, statusNote: '旧提示' } });
    assert.doesNotMatch(json, /callback|frank_bean_card|刷新中|旧提示/);
    const links = card.body.elements.filter(el => el.tag === 'button');
    assert.equal(links.length, transcript.includes('审批') ? 1 : 0);
    if (links.length) {
      assert.equal(links[0].text.content, '打开审批');
      assert.equal(links[0].size, 'small');
      assert.equal(links[0].type, 'default');
      assert.deepEqual(links[0].behaviors, [{ type: 'open_url', default_url: approvalUrl }]);
    }
  }
});

function hasNestedTable(elements, inContainer = false) {
  for (const el of Array.isArray(elements) ? elements : []) {
    if (!el || typeof el !== 'object') continue;
    if (el.tag === 'table' && inContainer) return true;
    const nested = inContainer || ['column_set', 'column', 'collapsible_panel', 'interactive_container', 'form'].includes(el.tag);
    if (Array.isArray(el.columns) && hasNestedTable(el.columns, nested)) return true;
    if (Array.isArray(el.elements) && hasNestedTable(el.elements, nested)) return true;
  }
  return false;
}

function collectMarkdown(elements, out = []) {
  for (const el of Array.isArray(elements) ? elements : []) {
    if (!el || typeof el !== 'object') continue;
    if (el.tag === 'markdown') out.push(el.content);
    if (Array.isArray(el.columns)) collectMarkdown(el.columns, out);
    if (Array.isArray(el.elements)) collectMarkdown(el.elements, out);
  }
  return out;
}

test('schedule reply with markdown table renders a Schema 2.0 grey card with accurate KPI tiles, root table and status pills', () => {
  const reply = [
    '我查了飞书。今天(12 月 14 日,北京时间)下午有 **6 场会,3 场已接受、3 场待确认**。第一场 14:00 开始,**17:00–17:30 有 4 场重叠**。飞书任务里没查到今天到期的待办。',
    '',
    '| 时间 | 会议 | 状态 |',
    '|---|---|---|',
    '| 14:00–15:00 | [集团月度经营分析会](<[链接已省略]>) | 已接受 |',
    '| 15:00–16:30 | 产品维度拉通会议：产品品质供应链开发 | 已接受 |',
    '| 16:00–17:30 | 中国军区管理层周会 | 待确认 |',
    '| 16:30–17:30 | 军区薪酬方案反馈沟通 | 已接受 |',
    '| 16:30–17:30 | 北美亚马逊周例会 | 待确认 |',
    '| 17:00–18:30 | 日韩军区周例会 | 待确认 |',
    '',
    '我查的是 12 月 14 日 12:39 左右（北京时间）的飞书日历和任务。',
  ].join('\n');

  const built = buildBeanCard({
    ...ids,
    kind: 'reply',
    transcript: '帮我查一下今天下午的会议安排和待办',
    reply,
    recordedAt: Date.parse('2026-12-14T04:39:00Z'),
  });

  assert.ok(built);
  const { card, json } = built;
  assert.equal(card.schema, '2.0');
  assert.equal(card.config.width_mode, 'default');
  assert.equal(card.header.template, 'grey');
  assert.equal(card.header.icon.token, 'calendar_colorful');
  assert.equal(card.header.title.content, '日程与待办速览');
  assert.equal(card.header.subtitle.content, '录音豆 · 12-14 12:39（北京时间）');
  assert.equal(card.header.text_tag_list[0].color, 'orange');
  assert.equal(hasNestedTable(card.body.elements), false);
  assert.equal(buttons(card)[2].text.content, '打开日历');

  const kpi = card.body.elements.find(el => el.tag === 'column_set' && el.columns.length === 3);
  assert.ok(kpi);
  assert.deepEqual(
    kpi.columns.map(c => c.elements.map(e => e.text.content)),
    [['会议总数', '6 场'], ['已接受', '3 场'], ['撞会 17:00–17:30', '3 场待定']]
  );

  const table = card.body.elements.find(el => el.tag === 'table');
  assert.ok(table);
  assert.equal(table.rows.length, 6);
  assert.equal(table.rows[0].col_1, '集团月度经营分析会');
  assert.equal(table.columns[2].data_type, 'options');
  assert.deepEqual(table.rows[0].col_2, [{ text: '已接受', color: 'green' }]);
  assert.deepEqual(table.rows[2].col_2, [{ text: '待确认', color: 'orange' }]);
  assert.doesNotMatch(json, /链接已省略|\|\s*---/);
  assert.ok(Buffer.byteLength(json) <= 24_000);
  assert.ok(cardEnvelopeBytes(json) <= 28_000);
});

test('dense replies stay within 180 elements including nested columns and action buttons', () => {
  const count = nodes => nodes.reduce((n, el) => n + 1 + count(el.elements ?? []) + count(el.columns ?? []), 0);
  const reply = '日程\n\n' + '| 时间 | 会议 |\n|---|---|\n| 下午 | 周会 |\n\n补充说明\n\n'.repeat(200);
  const { card, json } = buildBeanCard({ ...ids, reply, actionState: { creatingTodo: true } });
  assert.ok(count(card.body.elements) <= 180);
  assert.equal(hasNestedTable(card.body.elements), false);
  assert.ok(buttons(card)[1].disabled);
  assert.ok(Buffer.byteLength(json) <= 24_000 && cardEnvelopeBytes(json) <= 28_000);
});

test('negated conflicts and task tables never invert meaning or mislabel tasks as meetings', () => {
  const noConflict = buildBeanCard({
    kind: 'reply',
    transcript: '明天会议有冲突吗',
    reply: '明天 14:00–15:00 没冲突。\n\n| 时间 | 会议 | 状态 |\n|---|---|---|\n| 14:00–15:00 | 周会 | 已接受 |\n| 16:00–17:00 | 复盘 | 已接受 |',
    recordedAt: Date.now(),
  });
  assert.equal(noConflict.card.header.text_tag_list[0].color, 'neutral');
  assert.equal(noConflict.card.header.text_tag_list[0].text.content, '录音豆');
  assert.doesNotMatch(noConflict.json, /撞会/);

  const tasks = buildBeanCard({
    kind: 'reply',
    transcript: '查一下待办',
    reply: '今天有两条待办。\n\n| 时间 | 待办安排 | 状态 |\n|---|---|---|\n| 10:00 | 审批预算 | 已完成 |\n| 14:00 | 复查周报 | 待处理 |',
    recordedAt: Date.now(),
  });
  const kpi = tasks.card.body.elements.find(el => el.tag === 'column_set' && el.columns.length === 3);
  assert.ok(kpi);
  assert.deepEqual(
    kpi.columns.map(c => c.elements.map(e => e.text.content)),
    [['事项总数', '2 项'], ['已完成', '1 项'], ['待处理', '1 项']]
  );
  assert.doesNotMatch(tasks.json, /已接受|待确认/);
});

test('oversized multi-table and quote-heavy replies flatten tables and enforce both 24 KB card and 28 KB envelope limits', () => {
  const fiveTables = Array.from({ length: 5 }, (_, idx) =>
    `| 指标${idx + 1} | 列2 | 列3 | 列4 | 列5 | 列6 | 列7 |\n|---|---|---|---|---|---|---|\n| 项目A | 1 | 2 | 3 | 4 | 5 | 6 |\n| 项目B | 2 | 3 | 4 | 5 | 6 | 7 |`
  ).join('\n\n');
  const hugeWithTables = buildBeanCard({
    ...ids,
    kind: 'reply',
    transcript: '长内容五表测试',
    reply: `概览。\n\n${fiveTables}\n\n` + '这是很长的说明内容。'.repeat(1800),
    recordedAt: Date.now(),
  });
  assert.ok(hugeWithTables);
  assert.ok(Buffer.byteLength(hugeWithTables.json) <= 24_000);
  assert.ok(cardEnvelopeBytes(hugeWithTables.json) <= 28_000);
  assert.equal(buttons(hugeWithTables.card).length, 2);
  for (const content of collectMarkdown(hugeWithTables.card.body.elements)) {
    assert.doesNotMatch(content, /\|\s*---+\s*\|/);
  }

  const quoteHeavy = buildBeanCard({
    ...ids,
    actionState: { refreshing: true, statusNote: '已保留上次结果' },
    kind: 'reply',
    transcript: '含大量引号',
    reply: '说明：' + '"引号内容"'.repeat(1600),
    recordedAt: Date.now(),
  });
  assert.ok(quoteHeavy);
  assert.ok(Buffer.byteLength(quoteHeavy.json) <= 24_000);
  assert.ok(cardEnvelopeBytes(quoteHeavy.json) <= 28_000);
  assert.equal(buttons(quoteHeavy.card)[0].disabled, true);
});

test('long secondary notes fold into a collapsible_panel and confirmation cards retain full transcript endings', () => {
  const longDetail = Array.from({ length: 12 }, (_, i) => `- 跟进事项 ${i + 1}：核对预算与交付时间节点，确认负责人与截止日期。`).join('\n');
  const built = buildBeanCard({
    kind: 'reply',
    transcript: '查一下我的待办',
    reply: `今天共有 12 项跟进事项。\n\n${longDetail}`,
    recordedAt: Date.now(),
  });
  assert.ok(built);
  assert.equal(built.card.header.icon.token, 'todo_colorful');
  assert.equal(built.card.header.text_tag_list[0].color, 'neutral');
  const panel = built.card.body.elements.find(el => el.tag === 'collapsible_panel');
  assert.ok(panel);
  assert.equal(panel.expanded, false);

  const longR4 = '同意付款五万元，' + '补充业务背景说明。'.repeat(540) + '最后更正，取消付款。';
  assert.ok(Array.from(longR4).length > 4800);
  const confirm = buildBeanCard({
    kind: 'confirmation',
    transcript: longR4 + ' <at user_id="all">all</at> token=secretval123',
    reply: '高风险拦截',
    riskLevel: 'R4',
    recordedAt: Date.now(),
    secrets: ['super-secret-xyz'],
  });
  assert.ok(confirm);
  assert.equal(confirm.card.header.template, 'red');
  assert.equal(confirm.card.header.icon.token, 'warning_outlined');
  assert.equal(confirm.card.header.text_tag_list[0].color, 'red');
  const transcriptEl = confirm.card.body.elements[0].columns[0].elements[1];
  assert.ok(transcriptEl.text.content.includes('最后更正，取消付款。'));
  assert.doesNotMatch(confirm.json, /secretval123|<at|super-secret-xyz/);
  assert.equal(cleanMarkdownArtifacts('## 二级标题\n[会务](<[链接已省略]>)<script>x</script>'), '**二级标题**\n会务x');
});
