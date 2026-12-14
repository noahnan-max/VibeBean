import { BridgeError } from './config.mjs';
import { redact } from './redact.mjs';
import { classifyRisk } from './risk-guard.mjs';

// V1 deliberately treats reminders as writes. In V2 only remove the owner's explicit
// task/reminder instruction, then classify everything left, including a second instruction.
const self = '我(?![们和与及]|跟(?!进)|(?:的)?(?:老板|同事|领导|团队|群|客户|朋友|家人|秘书|助理|主管|经理|总监|部门|司|公司))';
const taskVerb = '(?:记|加|建|设|登记|添加|新建|新增|创建|设置|设立|安排)(?:一下)?(?:一?[个条项份])?';
const when = '(?:今天|明天|明早|后天|下周|周[一二三四五六日]|早上|上午|下午|晚上|[0-9]+点)';
const task = '(?:记一下|记录一下|记下来|记一笔|(?:加入|加到|添加到|放到|放入|记到|记入)(?:我的|本人)?待办|' +
  taskVerb + '(?:我的|本人|个人)?(?:' + when + '的?)?(?:待办|任务|提醒|跟进事项))';
const personalTask = new RegExp('(?:帮我|给我|为我|请)?(?:' + task + '|提醒(?:一下)?(?:' + self + '|自己|本人))', 'gu');
const assignedTask = new RegExp('(?:给|为|替|帮)(?!' + self + '|自己|本人).{1,16}' + task +
  '|(?:待办|任务|提醒)(?:给|交由|分配到)(?!' + self + '|自己|本人).+', 'u');
const directedMessage = new RegExp(
  '(?:提醒|通知|回复|告诉|转告)(?!' + self + '|本人|自己|事项|内容|清单|列表|模板|邮件|草稿|文案|设置).+', 'u');
const timedReminder = new RegExp('提醒(?=' + when + ')', 'gu');
const requestToOthers = /(?:让|叫|请)(?!我|帮我|给我|提醒我|查|看|起草|整理).{1,12}(?:处理|提交|跟进|回复|执行|负责|确认|参加|交付|完成|开会)|指派|分派|派给|分配给|交给|催办(?!文案|草稿|模板)|催促|催一下|找.{1,12}(?:确认|沟通|核对)|问问|问一下.{1,10}(?:进度|情况)/u;
const contact = /联系|联络|私信|私聊|(?:打|回)(?:个|一下)?电话|回电|致电|抄送|转交|留言给|约见|邀约|拉人|拉进群|[建拉]一?个?群|群里说|邀请|contact|invite/iu;
const outbound = /对外|群发|发群|外发|发送|转发|发布|推送|发出|发往|发至|寄给|寄出|转给|共享给|分享给|发一?[条份封个]|发.{1,16}给(?!我)|群公告|send|forward|publish|broadcast/iu;
const mutation = /修改|更改|变更|更新|改成|改为|撤销|取消|预[订定约]|订票|订房|订餐|提交|执行|写入|部署|重启|回滚|清理|开(?:个|通)?账号|开通|授权给|设权限|改权限|停用|禁用|解绑|重置密码|cancel|modify|booking|booka|reschedule/iu;
const critical = /批[准复了]|签字|签核|签约|报销|拨款|划款|划账|提现|充值|汇钱|转款|付尾款|付定金|付预付款|结账|结算|付款|付费|扣钱|发红包|开发票|开票|销户|注销|作废|删掉|删库|删表|抹除|格式化|销毁|删除|清除|移除|reject|payment|payinvoice|transferfunds|erase|destroy/iu;
const money = /(?:转|汇|付|打|划)(?:给.{1,16})?[0-9零一二三四五六七八九十百千万亿]+(?:元|块|万|美元|人民币)|(?:给|向)(?!我|自己|本人).{1,16}(?:付|结|打|转)(?:款|钱|尾款|定金|费|账)|(?:给|为)(?!我|自己|本人).{1,12}(?:开(?:个|通)?账号|开通|办(?:个|理)?)/u;
const negative = /不要|不用|别再|先别|别给|别帮|不需要|无需|禁止|不许|切勿|别提醒|别记/u;

export function classifyDispatch(text, mode) {
  const risk = classifyRisk(text);
  const input = text.normalize('NFKC').toLowerCase().replace(/[\s\p{P}\p{S}\p{Cf}\p{Cc}]/gu, '');
  const reminderLabel = /^提醒[:：，,]/u.test(text);
  const rest = input.replace(personalTask, '');
  const candidate = mode === 'todo' || (mode === 'auto' && (rest !== input || reminderLabel ||
    /^(?:我的|本人|个人)?待办[:：，,\s]/u.test(text)));
  const residual = classifyRisk(rest);
  if (risk.riskLevel === 'R4' || residual.riskLevel === 'R4' || critical.test(input) || money.test(input))
    return { route: 'confirm', riskLevel: 'R4' };
  // A heading or a timed reminder has no addressee. Other verbs still apply to the full text.
  const recipients = (reminderLabel ? input.slice(2) : input).replace(/提醒一下/gu, '提醒').replace(timedReminder, '');
  if (assignedTask.test(input) || directedMessage.test(recipients) || requestToOthers.test(rest) ||
      contact.test(input) || outbound.test(input) || mutation.test(input) || /[@＠]\S/u.test(text) ||
      (candidate && negative.test(input)) || (candidate ? residual : risk).requiresConfirmation)
    return { route: 'confirm', riskLevel: 'R3' };
  return { route: candidate ? 'todo' : 'query', riskLevel: risk.riskLevel };
}

export function prepareDispatch(data, source) {
  const { mode = 'auto', dueDate = null } = data;
  if (!['auto', 'query', 'todo'].includes(mode)) throw new BridgeError('INVALID_MODE', 400);
  if (dueDate !== null && (typeof dueDate !== 'string' || !/^\d{4}-\d\d-\d\d$/.test(dueDate) ||
      !Number.isFinite(Date.parse(dueDate)) || new Date(dueDate).toISOString().slice(0, 10) !== dueDate))
    throw new BridgeError('INVALID_DUE_DATE', 400);
  // A preview may be truncated just before a high-risk instruction. Never promote it.
  const text = source ? (source.mode === 'note' ? source.note : source.transcriptFull) : data.text;
  if (typeof text !== 'string' || !text.trim()) throw new BridgeError(source ? 'TRANSCRIPT_REQUIRED' : 'INVALID_TEXT', 400);
  if (!text.isWellFormed() || Array.from(text.trim()).length < 2) throw new BridgeError('INVALID_TEXT', 400);
  const { route, riskLevel } = classifyDispatch(text.trim(), mode);
  // 3094 checks action.length (UTF-16) before accepting the entire candidate.
  if (route === 'todo' && text.length > 500) throw new BridgeError('TEXT_TOO_LONG_FOR_TODO', 400);
  if (route === 'query' && Array.from(text).length > 2000) throw new BridgeError('TEXT_TOO_LONG', 400);
  return { route, text, dueDate, riskLevel, idempotencyKey: data.idempotencyKey };
}

export async function dispatch(input, { adapter, createTodoCandidate, secrets, assertAuthorized = () => {}, beforeSend = () => {} }) {
  const { route, text, riskLevel } = input;
  const base = { ok: true, duplicate: false, riskLevel, reply: null, finalizationId: null,
    reviewPackageId: null, publishStatus: null };
  if (route === 'confirm') return { ...base, outcome: 'needs_confirmation',
    message: '这项操作需要你在飞书里核对确认，我没有执行。' };
  if (route === 'query') {
    assertAuthorized();
    const result = await adapter(text, undefined, { assertAuthorized });
    return { ...base, outcome: 'answered', reply: redact(result.reply, secrets),
      message: result.deliver ? '已完成查询或起草。' : '当前为本地演练，未请求 Frank。' };
  }
  const result = await createTodoCandidate(input, { assertAuthorized, beforeSend });
  if (!result) return { ...base, outcome: 'dry_run', message: '已在本地检查待办内容，未发送确认卡。' };
  const safeId = id => typeof id === 'string' && /^[a-zA-Z0-9._-]{1,160}$/.test(id) && redact(id, secrets) === id ? id : null;
  const sent = ['card_message_readback_verified', 'already_sent', 'sent'].includes(result.publishStatus);
  return { ...base, duplicate: result.duplicate === true, finalizationId: safeId(result.finalizationId),
    reviewPackageId: safeId(result.reviewPackageId),
    publishStatus: sent || result.publishStatus === 'prepared_only' ? result.publishStatus : 'unknown',
    outcome: sent ? 'candidate_card_sent' : 'needs_confirmation',
    message: sent ? '待办确认卡已发到飞书私聊，确认后才会登记。' :
      result.publishStatus === 'prepared_only' ? '待办候选已准备，确认卡尚未发送。' : '确认卡送达情况不明，请先在飞书私聊核对。' };
}
