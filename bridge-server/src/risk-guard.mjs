const selfOnly = '我(?![们和跟与及]|(?:的)?(?:老板|同事|领导|团队|群|客户|朋友|家人|秘书|助理|主管|经理|总监|部门|司|公司))';
const approval = /^(?:好的?|请|我|可以|帮我|麻烦|那就|直接|全部|予以|这笔|这个|就|嗯|frank|不){0,6}(?:同意|批准|通过|拒绝|驳回|确认|批了|approve|reject|confirm)(?:吧|了|一下|啊|可以|就行|好的?|收到){0,5}$/u;
const critical = /同意|批准|驳回|拒绝|审批|核准|批复|签批|(?:确认|通过|批了).{0,8}(?:报销|申请|订单|合同|预算|请假|单据)|(?:申请|报销|订单|合同|请假|单据).{0,8}(?:通过|确认)|转[账帐]|汇款|打款|打钱|转钱|付[款钱]|支付|收款|扣款|退款|放款|下单|签署|授权|权限|提权|管理员|grantaccess|approve|transfermoney|makepayment/u;
const destructive = /删除|删掉|删去|清除|清空|销毁|抹掉|移除|清理数据|删.{0,12}(?:数据|库|表|文件|记录|消息|账号|任务)|(?:生产|线上|正式|上线).{0,12}(?:发布|部署|更新|重启|回滚|环境)|(?:发布|部署|推送|更新|回滚).{0,12}(?:生产|线上|正式)|上线|delete|droptable|deploy/u;
const write = new RegExp(
  `群发|发群|外发|转发|发送|发出|发给(?!${selfOnly})|发到(?!${selfOnly})|发往|推送|发.{0,8}(?:消息|邮件|短信|群里|朋友圈|客户|外部|微信|飞书)|(?:给(?!${selfOnly})|向(?!${selfOnly})|群里|群内|对外).{0,24}发|发布|建群|拉群|邀请|提交|执行|写入|新建|创建|添加|新增|设个|设置|修改|更改|更新|取消|安排(?:一下|个|一场|一个|会议|明天|今天|下周)|预订|提醒我|send|publish|broadcast`,
  'u'
);
const outboundContact = new RegExp(`(?:联系|转告).+|(?:回复|告诉|通知)(?!${selfOnly}).+`, 'u');
const draft = /起草|草稿|拟一|拟个|草拟|帮我写|写一|撰写|润色|拟定|改写|draft/u;
const personal = /我|安排|日历|日程|会议|任务|待办|行程|邮件|经营|营收|收入|利润|成本|销量|销售|库存|公司|业绩|预算|数据|知识库|飞书|报表|gtm|roadmap|sku/u;

export function classifyRisk(text) {
  const input = text.normalize('NFKC').toLowerCase().replace(/[\s\p{P}\p{S}\p{Cf}]/gu, '');
  let riskLevel = 'R0';
  if (approval.test(input) || critical.test(input) || destructive.test(input)) riskLevel = 'R4';
  else if (write.test(input)) riskLevel = 'R3';
  else if (draft.test(input)) riskLevel = 'R2';
  else if (outboundContact.test(input)) riskLevel = 'R3';
  else if (personal.test(input)) riskLevel = 'R1';
  return { riskLevel, requiresConfirmation: riskLevel === 'R3' || riskLevel === 'R4' };
}

export function confirmationPrompt(text) {
  return `这涉及高风险操作，我没有执行。请在飞书里核对并手动确认。我听到的是「${text}」。`;
}
