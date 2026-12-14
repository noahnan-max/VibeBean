export function sanitizeTranscript(text, secrets = []) {
  text = String(text ?? '');
  for (const secret of secrets) if (secret) text = text.replaceAll(secret, '〔已隐藏〕');
  return text
    .replace(/[\u0000-\u0008\u000b-\u001f\u007f\u200b-\u200f\u202a-\u202e\ufeff]/gu, '')
    .replace(/<\/?at\b[^>]*>/giu, '')
    .replace(/(?:bearer\s+|(?:\b[\w-]{0,48}(?:secret|token|signature|password|api[_-]?key)|密钥|密码)\s*["']?\s*[:=：]\s*["']?)[^\s"',，。]+/giu, '〔已隐藏〕')
    .replace(/(?:[a-f0-9]{32,}|(?:sk-|cli_|ou_|oc_|om_|t-|u-)[\w-]{10,})/giu, '〔已隐藏〕')
    .replace(/(?:file:\/\/|~?\/(?:Users|private|var|etc|opt|tmp|home|usr|Volumes|root|Library|api|srv|data|mnt)\/|(?:~|\.{1,2})\/|[a-z]:\\)[^\s，。；」“”]+/giu, '〔本地位置〕')
    .replace(/(?:^|[\s「（(])(?:\/[\w.-]+){2,}[^\s，。；」“”]*/gu, '〔本地位置〕')
    .trim();
}

export function sanitize(text, secrets = []) {
  return sanitizeTranscript(text, secrets)
    .replace(/(?:负责搭档\s*[：:]?\s*)?(?:Drucker|Buffett|Linus|Clara|Orson)\s*(?:整理)?/giu, '我')
    .replace(/负责搭档/g, '我')
    .replace(/(?:我[、,，]\s*)+我/g, '我')
    .trim();
}

export function shorten(text, max = 200) {
  const chars = Array.from(String(text ?? ''));
  return chars.length <= max ? chars.join('') : chars.slice(0, max - 1).join('') + '…';
}

const MAX_CARD_JSON_BYTES = 24_000;
const MAX_ENVELOPE_BYTES = 28_000;
const MAX_TABLES = 5;
const TABLE_SEP_CELL = /^:?-{2,}:?$/;
const NUMERIC_CELL = /^[+-]?(?:(?:¥|\$|RMB|USD)\s*)?\d[\d,]*(?:\.\d+)?\s*(?:%|％|pp|个百分点|亿元|万元|千元|元|亿|万|千|件|台|单|人|次|个|天|小时|秒|ms|s|x|倍)?$/i;
const STATUS_HEADER = /^(?:状态|进度|结果|确认状态|回应|情况|status)$/i;
const NEGATION = /(?:没有|没|无|未|不|零|不存在|并无|并未)/u;
const BEIJING_PARTS = new Intl.DateTimeFormat('en-US', {
  timeZone: 'Asia/Shanghai',
  month: '2-digit',
  day: '2-digit',
  hour: '2-digit',
  minute: '2-digit',
  hour12: false,
});

export const BEAN_CARD_STYLE = Object.freeze({
  text_size: {
    kpi_num: { default: 'heading-3', pc: 'heading-3', mobile: 'heading-4' },
    caption: { default: 'notation', pc: 'notation', mobile: 'notation' },
  },
  color: {
    'j-ink': { light_mode: 'rgba(29,29,31,1)', dark_mode: 'rgba(245,245,247,1)' },
    'j-muted': { light_mode: 'rgba(110,110,115,1)', dark_mode: 'rgba(156,163,175,1)' },
    'j-surface': { light_mode: 'rgba(246,247,249,1)', dark_mode: 'rgba(38,40,44,1)' },
    'j-accent': { light_mode: 'rgba(43,76,126,1)', dark_mode: 'rgba(125,168,235,1)' },
    'j-orange': { light_mode: 'rgba(217,119,6,1)', dark_mode: 'rgba(251,191,36,1)' },
    'j-red': { light_mode: 'rgba(197,43,18,1)', dark_mode: 'rgba(255,128,107,1)' },
    'j-green': { light_mode: 'rgba(21,128,61,1)', dark_mode: 'rgba(74,222,128,1)' },
  },
});

const plain = (content, extra = {}) => ({ tag: 'plain_text', content: String(content ?? ''), ...extra });
const divText = (content, size, color) => ({
  tag: 'div',
  text: plain(content, { ...(size ? { text_size: size } : {}), ...(color ? { text_color: color } : {}) }),
});
const md = (content, extra = {}) => ({ tag: 'markdown', content: String(content ?? ''), margin: '0px', ...extra });

const APPROVAL_URL = 'https://applink.feishu.cn/client/mini_program/open?appId=cli_9cb844403dbb9108';
const TASK_LIST_URL = 'https://applink.feishu.cn/client/todo/open';
export const TODO_UNKNOWN_NOTE = '待办创建状态尚未确认，请先到飞书任务核对，避免重复创建。';
export const TODO_CREATED_NOTE = '已创建飞书待办';
export const CANCELLED_NOTE = '你已取消这次语音查询。';

// Only locally authored explanations may cross from an error into the card.
export function failureMessage(code) {
  switch (code) {
    case 'COMMAND_EXPIRED': return '这条语音指令已超过有效处理时间，请重新录音再问。';
    case 'QUERY_INTERRUPTED': return '服务刚重启，上次查询已中断，点「重新查最新」可重新查询。';
    case 'VOICE_JOB_INTERRUPTED': return 'Frank 刚重启刷新导致本次查询中断，点「重新查最新」即可重新获取。';
    case 'CARD_PATCH_FAILED': return '本次回复未能刷新到卡片，点「重新查最新」可重新获取。';
    case 'VOICE_TIMEOUT':
    case 'VOICE_RESEARCH_TIMEOUT': return '这次查询超时了，请稍后再试。';
    case 'VOICE_RESEARCH_BUSY': return '目前查询较多，Frank 暂时忙不过来，请稍后再试。';
    case 'VOICE_REQUEST_FAILED': return '暂时连不上查询服务，请稍后再试。';
    case 'EMPTY_REPLY':
    case 'VOICE_EMPTY_REPLY': return '这次没有收到有效的查询结果，可以重试或换个说法再问。';
    case 'OWNER_DM_NOT_ALLOWED':
    case 'VOICE_AUDIENCE_CHANGED': return '这次查询的结果无法在当前私聊展示，请稍后再试。';
    default: return '这次查询没有完成，请稍后再试。';
  }
}

// These notices never display an upstream answer or expose actions, even for calendar and task queries.
const notices = new Map([
  ['cancelled', { title: '本次查询已取消', badge: '已取消', text: CANCELLED_NOTE }],
  ['expired', { title: '本次查询已过期', badge: '已过期', text: failureMessage('COMMAND_EXPIRED') }],
  ['unsaved', { title: '本次查询未完成', badge: '未完成', text: '这条语音指令未能保存，请重新录音再问。' }],
]);

const button = (label, options) => ({
  tag: 'button', text: plain(label), type: 'default', size: 'small', width: 'fill', ...options,
});
const openUrl = (label, url) => button(label, { behaviors: [{ type: 'open_url', default_url: url }] });

export function isFeishuAppLink(url) {
  return typeof url === 'string' &&
    /^https:\/\/applink\.(?:feishu\.cn|larkoffice\.com|larksuite\.com)\/[^\s\\\x00-\x1f\x7f]+$/i.test(url) &&
    URL.canParse(url);
}

export function isFeishuTaskLink(url) {
  return isFeishuAppLink(url) && /^\/client\/(?:todo|tasks?)\/[^/]+/.test(new URL(url).pathname);
}

export function hasTaskReceipt({ taskGuid, taskUrl }) {
  return typeof taskGuid === 'string' && !!taskGuid.trim() && isFeishuTaskLink(taskUrl);
}

function actionBar(title, deviceId, commandId, { refreshing, creatingTodo, taskUrl }, needsCheck) {
  const buttons = [];
  if ([deviceId, commandId].every(id => typeof id === 'string' && id.trim())) {
    const callback = (action, busy) => ({
      name: 'frank_bean_card_' + action,
      ...(busy ? { disabled: true } : { behaviors: [{ type: 'callback', value: {
        namespace: 'frank_bean_card', action, device_id: deviceId, command_id: commandId,
      } }] }),
    });
    buttons.push(button(refreshing ? '正在刷新…' : '重新查最新', {
      type: 'primary_filled', ...callback('refresh', refreshing),
    }));
    if (isFeishuTaskLink(taskUrl)) buttons.push(openUrl('查看待办', taskUrl));
    else if (needsCheck) buttons.push(openUrl('核对待办', TASK_LIST_URL));
    else buttons.push(button(creatingTodo ? '创建待办中…' : '转为待办', callback('create_todo', creatingTodo)));
  }
  if (title.includes('日程')) buttons.push(openUrl('打开日历', 'https://applink.feishu.cn/client/calendar/open'));
  else if (title.includes('待办')) buttons.push(openUrl('打开任务', TASK_LIST_URL));
  else if (title.includes('审批')) buttons.push(openUrl('打开审批', APPROVAL_URL));
  if (!buttons.length) return null;
  return {
    tag: 'column_set', flex_mode: 'none', horizontal_spacing: '8px',
    columns: buttons.map(el => ({ tag: 'column', width: 'weighted', weight: 1, elements: [el] })),
  };
}

function formatBeijingTime(value) {
  const date = new Date(value ?? Date.now());
  if (!Number.isFinite(date.getTime())) return '刚刚';
  const map = Object.fromEntries(BEIJING_PARTS.formatToParts(date).map(p => [p.type, p.value]));
  const hour = map.hour === '24' ? '00' : map.hour;
  return `${map.month}-${map.day} ${hour}:${map.minute}（北京时间）`;
}

export function cleanMarkdownArtifacts(text) {
  return String(text ?? '')
    .replace(/\r\n?/g, '\n')
    .replace(/\[([^\]]+)\]\(\s*<?\s*(?:\[链接已省略\]|〔(?:已隐藏|本地位置)〕)\s*>?\s*\)/gu, '$1')
    .replace(/<\s*\[链接已省略\]\s*>/gu, '')
    .replace(/^[ \t]*#{1,4}[ \t]+(.+?)[ \t]*#*$/gmu, '**$1**')
    .replace(/<\/?[a-z][a-z0-9-]*\b[^>]*>/giu, m => (/^<br\b|^<\/p>/i.test(m) ? '\n' : ''))
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

function cleanCell(value) {
  return cleanMarkdownArtifacts(value)
    .replace(/\*\*|__|`/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

function escapePlainForMd(value) {
  return String(value ?? '').replace(/[\\*_~`[\]()<>#]/g, ch => ({
    '\\': '&#92;', '*': '&#42;', '_': '&#95;', '~': '&#126;', '`': '&#96;',
    '[': '&#91;', ']': '&#93;', '(': '&#40;', ')': '&#41;', '<': '&#60;', '>': '&#62;', '#': '&#35;',
  }[ch] ?? ch));
}

function splitTableRow(line) {
  const trimmed = line.trim();
  if (!trimmed.includes('|')) return null;
  let body = trimmed;
  if (body.startsWith('|')) body = body.slice(1);
  if (body.endsWith('|')) body = body.slice(0, -1);
  const cells = body.split('|').map(cleanCell);
  return cells.length >= 2 ? cells : null;
}

function isTableSeparator(line, expectedCols) {
  const cells = splitTableRow(line);
  if (!cells || cells.length !== expectedCols) return false;
  return cells.every(cell => TABLE_SEP_CELL.test(cell.replace(/\s+/g, '')));
}

export function parseAnswerBlocks(answer) {
  const lines = cleanMarkdownArtifacts(answer).split('\n');
  const blocks = [];
  let textBuf = [];
  const flushText = () => {
    const raw = textBuf.join('\n').trim();
    textBuf = [];
    if (!raw) return;
    for (const para of raw.split(/\n(?:[^\S\n]*\n)+/).map(p => p.trim()).filter(Boolean)) {
      blocks.push({ type: 'text', content: para });
    }
  };
  for (let i = 0; i < lines.length;) {
    const headers = splitTableRow(lines[i]);
    if (headers && headers.length >= 2 && headers.length <= 20 && i + 1 < lines.length && isTableSeparator(lines[i + 1], headers.length)) {
      const rows = [];
      let j = i + 2;
      while (j < lines.length) {
        const row = splitTableRow(lines[j]);
        if (!row || row.length !== headers.length) break;
        if (row.some(Boolean)) rows.push(row);
        j++;
      }
      if (rows.length >= 1) {
        flushText();
        blocks.push({ type: 'table', headers, rows });
        i = j;
        continue;
      }
    }
    textBuf.push(lines[i]);
    i++;
  }
  flushText();
  return blocks;
}

function tableToBullets(table) {
  return table.rows
    .map(r => `• **${escapePlainForMd(r[0])}**｜${r.slice(1).map(escapePlainForMd).join(' · ')}`)
    .join('\n');
}

function statusOptionColor(text) {
  const value = String(text ?? '').trim();
  if (/已接受|已完成|已通过|正常|成功|在线|已确认|就绪/u.test(value)) return 'green';
  if (/待确认|待回应|待处理|进行中|重叠|撞会|待拍板|需关注|未回应/u.test(value)) return 'orange';
  if (/已拒绝|已取消|逾期|失败|阻塞|异常|高风险|冲突/u.test(value)) return 'red';
  return 'grey';
}

function buildTableElement(table) {
  const columns = table.headers.map((header, index) => {
    const cells = table.rows.map(r => r[index]).filter(Boolean);
    const isStatus = STATUS_HEADER.test(header) && cells.length > 0 && cells.every(c => Array.from(c).length <= 8);
    if (isStatus) {
      return { name: `col_${index}`, display_name: header, width: 'auto', data_type: 'options' };
    }
    const numericCount = cells.filter(c => NUMERIC_CELL.test(c.replace(/\u2212/g, '-'))).length;
    const isNumeric = index > 0 && cells.length > 0 && numericCount >= Math.ceil(cells.length * 0.7);
    return {
      name: `col_${index}`,
      display_name: header || `列${index + 1}`,
      width: 'auto',
      data_type: 'text',
      ...(isNumeric ? { horizontal_align: 'right' } : { horizontal_align: 'left' }),
    };
  });
  const rows = table.rows.map(row => Object.fromEntries(columns.map((col, idx) => {
    const val = row[idx] ?? '';
    if (col.data_type === 'options') {
      return [col.name, val ? [{ text: val, color: statusOptionColor(val) }] : []];
    }
    return [col.name, val];
  })));
  return {
    tag: 'table',
    page_size: Math.min(Math.max(rows.length, 3), 10),
    row_height: 'low',
    header_style: { text_align: 'left', background_style: 'grey', bold: true },
    columns,
    rows,
  };
}

function hasAffirmativeIssue(text) {
  const clauses = String(text ?? '').split(/[。！？；;\n]+/u);
  return clauses.some(clause => {
    const match = /(?:重叠|撞会|冲突|逾期|超期|异常|风险|告警)/u.exec(clause);
    if (!match) return false;
    const before = clause.slice(Math.max(0, match.index - 8), match.index);
    return !NEGATION.test(before);
  });
}

function inferHeaderMeta({ transcript, reply }) {
  const combined = `${transcript}\n${reply}`;
  const hasConflict = hasAffirmativeIssue(reply);
  let title = 'Frank 语音回复';
  let iconToken = 'ai-common_colorful';
  if (/(?:会议|日程|日历|安排)/u.test(combined) && /(?:待办|任务)/u.test(combined)) {
    title = '日程与待办速览';
    iconToken = 'calendar_colorful';
  } else if (/(?:会议|日程|日历)/u.test(combined)) {
    title = '日程安排速览';
    iconToken = 'calendar_colorful';
  } else if (/(?:待办|在办|任务)/u.test(combined)) {
    title = '待办事项速览';
    iconToken = 'todo_colorful';
  } else if (/(?:审批|报销|请假)/u.test(combined)) {
    title = '审批进展速览';
    iconToken = 'approval_colorful';
  } else if (/(?:营收|毛利|利润|销量|经营|业绩|驾驶舱|成本)/u.test(combined)) {
    title = '经营数据速览';
    iconToken = 'ai-common_colorful';
  }
  const badge = hasConflict ? '需关注' : '录音豆';
  const badgeColor = hasConflict ? 'orange' : 'neutral';
  return { title, iconToken, badge, badgeColor };
}

function findAffirmativeOverlap(reply) {
  for (const clause of String(reply ?? '').split(/[。！？；;\n]+/u)) {
    const match = /(\d{1,2}:\d{2}\s*[–—-]\s*\d{1,2}:\d{2})([^。；\n]{0,16}?)(重叠|撞会|冲突)/u.exec(clause);
    if (!match) continue;
    const prefix = clause.slice(Math.max(0, match.index - 6), match.index) + match[2];
    if (!NEGATION.test(prefix)) return match[1].replace(/\s+/g, '');
  }
  return null;
}

function extractMetrics(reply, blocks) {
  const firstTable = blocks.find(b => b.type === 'table');
  if (!firstTable || firstTable.rows.length < 2) return [];
  const statusIdx = firstTable.headers.findIndex(h => STATUS_HEADER.test(h));
  if (statusIdx < 0) return [];
  const headerText = firstTable.headers.join(' ');
  const isMeetingTable = /(?:会议|日程|议程)/u.test(headerText) && !/(?:待办|任务)/u.test(headerText) && /(?:时间|时段)/u.test(headerText);
  const isTaskTable = !isMeetingTable && /(?:待办|任务|事项|工作)/u.test(headerText);

  if (isMeetingTable) {
    let accepted = 0;
    let pending = 0;
    for (const row of firstTable.rows) {
      const s = row[statusIdx] ?? '';
      if (/^(?:已接受|已确认)$/u.test(s)) accepted++;
      else if (/^(?:待确认|待回应|未回应)$/u.test(s)) pending++;
    }
    if (accepted + pending !== firstTable.rows.length) return [];
    const overlap = findAffirmativeOverlap(reply);
    const tiles = [
      { label: '会议总数', value: `${firstTable.rows.length} 场`, color: 'j-ink' },
      { label: '已接受', value: `${accepted} 场`, color: 'j-green' },
      { label: '待确认', value: `${pending} 场`, color: pending > 0 ? 'j-orange' : 'j-muted' },
    ];
    if (overlap && pending > 0) {
      tiles[2] = { label: `撞会 ${overlap}`, value: `${pending} 场待定`, color: 'j-orange' };
    }
    return tiles;
  }

  if (isTaskTable) {
    let done = 0;
    let open = 0;
    for (const row of firstTable.rows) {
      const s = row[statusIdx] ?? '';
      if (/^(?:已完成|已关闭|已办结)$/u.test(s)) done++;
      else if (/^(?:待处理|进行中|待办|未完成|逾期)$/u.test(s)) open++;
    }
    if (done + open !== firstTable.rows.length) return [];
    return [
      { label: '事项总数', value: `${firstTable.rows.length} 项`, color: 'j-ink' },
      { label: '已完成', value: `${done} 项`, color: 'j-green' },
      { label: '待处理', value: `${open} 项`, color: open > 0 ? 'j-orange' : 'j-muted' },
    ];
  }

  return [];
}

function buildKpiBand(tiles) {
  return {
    tag: 'column_set',
    flex_mode: 'none',
    horizontal_spacing: '8px',
    columns: tiles.map(tile => ({
      tag: 'column',
      width: 'weighted',
      weight: 1,
      background_style: 'j-surface',
      padding: '10px 10px 10px 10px',
      vertical_spacing: '2px',
      elements: [
        divText(tile.label, 'caption', 'j-muted'),
        divText(tile.value, 'kpi_num', tile.color ?? 'j-ink'),
      ],
    })),
  };
}

function keepEnds(text, max) {
  const chars = Array.from(String(text ?? ''));
  if (chars.length <= max) return chars.join('');
  const sep = '\n…（中间省略）…\n';
  const budget = Math.max(20, max - Array.from(sep).length);
  const tail = Math.floor(budget * 0.45);
  const head = budget - tail;
  return chars.slice(0, head).join('') + sep + chars.slice(-tail).join('');
}

function buildTranscriptBlock(transcript, label = '你的语音指令', maxChars = 600, preserveTail = false) {
  return {
    tag: 'column_set',
    flex_mode: 'none',
    background_style: 'j-surface',
    columns: [
      {
        tag: 'column',
        width: 'weighted',
        weight: 1,
        padding: '8px 12px 8px 12px',
        vertical_spacing: '2px',
        elements: [
          divText(label, 'caption', 'j-muted'),
          divText(preserveTail ? keepEnds(transcript, maxChars) : shorten(transcript, maxChars), undefined, 'j-ink'),
        ],
      },
    ],
  };
}

function buildCollapsibleDetails(title, content) {
  return {
    tag: 'collapsible_panel',
    expanded: false,
    background_color: 'grey',
    padding: '8px 12px 8px 12px',
    header: {
      title: plain(title),
      vertical_align: 'center',
      icon: { tag: 'standard_icon', token: 'down-small-ccm_outlined', size: '14px 14px' },
      icon_position: 'right',
      icon_expanded_angle: -180,
    },
    elements: [md(content)],
  };
}

function isSourceFootnote(text) {
  return /^(?:我查的是|数据来源|口径说明|统计口径|来源[：:]|注[：:]|说明[：:])/u.test(text.trim());
}

function countElements(elements) {
  let count = 0;
  for (const el of Array.isArray(elements) ? elements : []) {
    if (!el || typeof el !== 'object') continue;
    count++;
    if (Array.isArray(el.columns)) count += countElements(el.columns);
    if (Array.isArray(el.elements)) count += countElements(el.elements);
  }
  return count;
}

export function cardEnvelopeBytes(cardJson) {
  return Buffer.byteLength(JSON.stringify({
    receive_id: 'oc_' + '0'.repeat(100),
    msg_type: 'interactive',
    content: cardJson,
    uuid: 'bean-' + '0'.repeat(40),
  }));
}

function serializeIfWithinBudget(card) {
  if (countElements(card.body.elements) > 180) return null;
  const json = JSON.stringify(card);
  if (Buffer.byteLength(json) > MAX_CARD_JSON_BYTES) return null;
  if (cardEnvelopeBytes(json) > MAX_ENVELOPE_BYTES) return null;
  return json;
}

export function buildBeanCard({ kind = 'reply', transcript = '', reply = '', riskLevel = 'R1', recordedAt,
  deviceId, commandId, actionState = { refreshing: false, creatingTodo: false, taskUrl: null, statusNote: null },
  secrets = [] }) {
  const safeTranscript = sanitizeTranscript(transcript, secrets);
  const timeLabel = formatBeijingTime(recordedAt);

  if (kind === 'confirmation') {
    const isCritical = riskLevel === 'R4';
    const color = isCritical ? 'red' : 'orange';
    const makeConfirmation = maxChars => ({
      schema: '2.0',
      config: {
        update_multi: true,
        enable_forward: false,
        width_mode: 'default',
        style: BEAN_CARD_STYLE,
        summary: { content: `录音豆｜高风险指令未执行（${riskLevel}）` },
      },
      header: {
        title: plain('高风险指令 · 未自动执行'),
        subtitle: plain(`录音豆安全拦截 · ${timeLabel}`),
        template: color,
        icon: { tag: 'standard_icon', token: 'warning_outlined' },
        text_tag_list: [{ tag: 'text_tag', text: plain('待你确认'), color }],
      },
      body: {
        direction: 'vertical',
        padding: '12px 16px 18px 16px',
        vertical_spacing: '12px',
        elements: [
          ...(safeTranscript ? [buildTranscriptBlock(safeTranscript, '我听到的语音指令', maxChars, true)] : []),
          md('**这条指令涉及对外发送、写操作或敏感审批，已按安全策略拦截，没有执行。**\n如果你确认需要办理，请直接在这里回复文字指示我执行。'),
          ...(safeTranscript.includes('审批') ? [openUrl('打开审批', APPROVAL_URL)] : []),
          divText(`拦截级别：${riskLevel} · 录音豆原件已保留`, 'caption', 'j-muted'),
        ],
      },
    });
    for (const limit of [3600, 2400, 1200]) {
      const card = makeConfirmation(limit);
      const json = serializeIfWithinBudget(card);
      if (json) return { card, json };
    }
    return null;
  }

  const progress = kind === 'progress';
  const failed = kind === 'reply' && actionState.failed === true;
  const notice = notices.get(kind);
  const localText = progress || failed || !!notice;
  let cleanedReply;
  if (progress || notice) {
    actionState = {};
    cleanedReply = notice?.text ?? '已收到你的语音指令，Frank 正在查证资料，完成后会自动原地更新这张卡片。';
  } else if (failed) {
    cleanedReply = shorten(cleanMarkdownArtifacts(sanitize(actionState.failureReason, secrets))) || failureMessage();
  } else cleanedReply = cleanMarkdownArtifacts(sanitize(reply, secrets));
  const blocks = localText
    ? [{ type: 'text', content: escapePlainForMd(cleanedReply) }]
    : parseAnswerBlocks(cleanedReply);
  if (!blocks.length) return null;

  const scene = inferHeaderMeta({ transcript: safeTranscript, reply: localText ? '' : cleanedReply });
  let { title, iconToken, badge, badgeColor } = scene;
  if (notice) {
    title = notice.title;
    badge = notice.badge;
    badgeColor = 'neutral';
  } else if (progress) {
    title = title.endsWith('速览') ? title.replace(/速览$/, ' · 查询中') : 'Frank 正在查询';
    badge = '查询中';
    badgeColor = 'blue';
  } else if (failed) {
    title = '本次查询未完成';
    iconToken = 'warning_outlined';
    badge = '可重试';
    badgeColor = 'orange';
  }
  const kpiTiles = localText ? [] : extractMetrics(cleanedReply, blocks);
  const needsCheck = actionState.todoState === 'unknown' && !isFeishuTaskLink(actionState.taskUrl);
  const bar = kind === 'reply' && actionBar(scene.title, deviceId, commandId, actionState, needsCheck);
  const statusNote = shorten(sanitize(actionState.statusNote, secrets));
  const tag = !failed && actionState.refreshing
    ? { tag: 'text_tag', text: plain('刷新中'), color: 'blue' }
    : { tag: 'text_tag', text: plain(badge), color: badgeColor };

  const trailingNotes = [];
  while (blocks.length > 1 && blocks.at(-1).type === 'text' && isSourceFootnote(blocks.at(-1).content)) {
    trailingNotes.unshift(blocks.pop().content);
  }

  const buildWithBlocks = (activeBlocks, extraNotes, { allowTables = true, includeKpi = true } = {}) => {
    const elements = [];
    if (safeTranscript) elements.push(buildTranscriptBlock(safeTranscript));

    let leadDone = false;
    let tableCount = 0;
    const secondaryTexts = [];

    for (const block of activeBlocks) {
      if (block.type === 'text') {
        if (!leadDone) {
          elements.push(md(block.content));
          if (includeKpi && kpiTiles.length) elements.push(buildKpiBand(kpiTiles));
          leadDone = true;
        } else {
          secondaryTexts.push(block.content);
        }
      } else if (block.type === 'table') {
        if (secondaryTexts.length) {
          elements.push(md(secondaryTexts.splice(0).join('\n\n')));
        }
        if (allowTables && tableCount < MAX_TABLES && block.headers.length <= 6) {
          elements.push(buildTableElement(block));
          tableCount++;
        } else {
          secondaryTexts.push(tableToBullets(block));
        }
      }
    }

    if (secondaryTexts.length) {
      const detailBody = secondaryTexts.join('\n\n');
      const lineCount = detailBody.split('\n').length;
      if (detailBody.length > 480 || lineCount > 8) {
        elements.push(buildCollapsibleDetails('展开补充说明与跟进建议', detailBody));
      } else {
        elements.push(md(detailBody));
      }
    }

    if (extraNotes.length) {
      const noteText = extraNotes.join('\n');
      if (noteText.length > 160) {
        elements.push(buildCollapsibleDetails('查看查询范围与口径说明', noteText));
      } else {
        elements.push(divText(noteText.replace(/\*\*/g, ''), 'caption', 'j-muted'));
      }
    }

    if (bar) elements.push(bar);
    if (statusNote) elements.push(divText(statusNote, 'caption', 'j-muted'));
    if (needsCheck && statusNote !== TODO_UNKNOWN_NOTE) elements.push(divText(TODO_UNKNOWN_NOTE, 'caption', 'j-muted'));
    elements.push(divText(progress ? '复杂查询可能需要 30–120 秒，无需重复发送' :
      '想继续追问或安排下一步，直接在这里回复我', 'caption', 'j-muted'));

    const summaryLead = shorten(cleanedReply.replace(/\*\*/g, '').split('\n', 1)[0], 80);
    return {
      schema: '2.0',
      config: {
        update_multi: true,
        enable_forward: false,
        width_mode: 'default',
        style: BEAN_CARD_STYLE,
        summary: { content: `${title}｜${summaryLead}` },
      },
      header: {
        title: plain(title),
        subtitle: plain(`录音豆 · ${timeLabel}`),
        template: failed ? 'orange' : 'grey',
        icon: { tag: 'standard_icon', token: iconToken },
        text_tag_list: [tag],
      },
      body: {
        direction: 'vertical',
        padding: '12px 16px 18px 16px',
        vertical_spacing: '12px',
        elements,
      },
    };
  };

  let card = buildWithBlocks(blocks, trailingNotes);
  let json = serializeIfWithinBudget(card);
  if (json) return { card, json };

  // Graceful trim: flatten tables to plain bullets so no raw markdown tables pile into one markdown element.
  const flattened = blocks
    .map(b => (b.type === 'table' ? tableToBullets(b) : b.content))
    .join('\n\n');
  for (const limit of [2600, 1600, 900]) {
    const trimmed = shorten(flattened, limit) + '\n…（内容较长，已精简展示）';
    card = buildWithBlocks([{ type: 'text', content: trimmed }], [], { allowTables: false, includeKpi: false });
    json = serializeIfWithinBudget(card);
    if (json) return { card, json };
  }
  return null;
}

export function isMinutesLink(url) {
  return typeof url === 'string' && url.length <= 2048 &&
    /^https:\/\/(?:[a-z0-9-]+\.)*(?:feishu\.cn|larksuite\.com|larkoffice\.com)\/minutes\/[a-z0-9_-]+\/?(?:[?#][^\s\\]*)?$/i.test(url) &&
    URL.canParse(url);
}

export function minutesTime(recordedAt) {
  const parts = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit',
    day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' }).formatToParts(recordedAt);
  const { year, month, day, hour, minute } = Object.fromEntries(parts.map(p => [p.type, p.value]));
  return `${year}-${month}-${day} ${hour}:${minute}`;
}

function minutesDuration(ms) {
  const seconds = Math.max(1, Math.round(ms / 1000));
  const hours = Math.floor(seconds / 3600), minutes = Math.floor(seconds / 60) % 60;
  return [hours && hours + ' 小时', minutes && minutes + ' 分', seconds % 60 && seconds % 60 + ' 秒']
    .filter(Boolean).join(' ');
}

const partLabels = {
  pending: '等待上传', drive_uploading: '上传中', drive_uploaded: '已上传', minutes_creating: '提交中',
  minutes_created: '已提交', minutes_ready: '已生成', unknown: '待核对', failed: '提交失败',
};

export function buildMinutesCard({ recordedAt, durationMs, marks = [], segments, errorCode }) {
  const quota = errorCode === 'MINUTES_QUOTA_EXCEEDED' ||
    segments.some(p => p.errorCode === 'MINUTES_QUOTA_EXCEEDED');
  const attention = quota || !!errorCode || segments.some(p => ['unknown', 'failed'].includes(p.state));
  const ready = segments.length && segments.every(p => p.state === 'minutes_ready');
  const submitted = segments.filter(p => ['minutes_created', 'minutes_ready'].includes(p.state)).length;
  const note = quota ? '额度已用尽，已停止提交后续分段' :
    errorCode === 'CANCELLED' && !submitted ? '已取消提交' :
    errorCode === 'CANCELLED' && submitted < segments.length ? `已提交 ${submitted} / ${segments.length} 段，其余分段已取消` :
    attention && submitted < segments.length ? '部分分段待核对' :
    ready ? '飞书妙记已生成' : submitted === segments.length ? '已提交，飞书妙记生成中' :
    `已提交 ${submitted} / ${segments.length} 段，后续进度会在这里更新`;
  const summary = [minutesDuration(durationMs), `共 ${segments.length} 段`];
  if (marks.length) summary.push(`${marks.length} 处重点标记`);
  const card = {
    schema: '2.0',
    config: { update_multi: true, enable_forward: false, width_mode: 'default', style: BEAN_CARD_STYLE,
      summary: { content: '录音豆妙记｜' + note } },
    header: { title: plain('录音豆妙记'), subtitle: plain(minutesTime(recordedAt) + '（北京时间）'),
      template: attention ? 'orange' : 'grey' },
    body: { direction: 'vertical', padding: '12px 16px 18px 16px', vertical_spacing: '8px', elements: [] },
  };
  // A single message has a finite budget. Keep the summary and status even for exceptionally long recordings.
  let limit = Math.min(segments.length, 88);
  for (;;) {
    const elements = [divText(summary.join('  ·  '))];
    for (const p of segments.slice(0, limit)) {
      const label = p.errorCode === 'CANCELLED' ? '已取消' : p.errorCode === 'MINUTES_QUOTA_EXCEEDED'
        ? '额度已用尽' : attention && p.state === 'pending' ? '未提交' : partLabels[p.state];
      elements.push(divText(`第 ${p.partNo} 段  ·  ${minutesDuration(p.durationMs)}  ·  ${label}`));
      if (isMinutesLink(p.minuteUrl)) elements.push(openUrl('打开妙记', p.minuteUrl));
    }
    if (limit < segments.length)
      elements.push(divText(`另有 ${segments.length - limit} 段，完整进度请在录音详情中查看`, 'caption', 'j-muted'));
    elements.push(divText(note, 'normal', attention ? 'j-orange' : 'j-muted'));
    card.body.elements = elements;
    const json = serializeIfWithinBudget(card);
    if (json) return { card, json };
    if (!limit) return null;
    limit--;
  }
}
