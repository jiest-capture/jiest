#!/usr/bin/env python3
"""One-time synthetic acceptance test. Do not optimize recognizers on these examples.

Independent contexts, deterministic entity generation, Unicode scalar offsets.
Prior records are recreated in memory to enforce normalized disjointness.
"""
from argparse import ArgumentParser
from hashlib import sha256
from pathlib import Path
from random import Random
from string import Formatter

if __package__:
    from . import corpus, holdout, holdout_final
else:
    import corpus
    import holdout
    import holdout_final

SEED = 3496271881
SHA256 = "d5858bdf1de91d2eec3ab3cf4520370c6acb17b92364cbcfd06100c1d77da061"
OUTPUT = Path(__file__).resolve().parents[2] / ".build/hanlp/v106/acceptance.jsonl"

# Fifteen independent templates per positive scenario and six fresh draws each.
PATTERNS = {
    "person": [
        "叫号通知：请{p}到三号窗口", "评审意见由{double}汇总。", "新建联系人\n显示名称 {p}",
        "刚才是{long}打来的电话", "用餐名单　{p}、{p}、{p}", "此订单为{dot}预订",
        "📖 {p} 的读书笔记", "现场负责人改为{double}", "请将表格抄送给{p}。",
        "首位报名者是{p}", "好友验证\n{dot}通过了你的申请", "排班确认：{long}（上午）",
        "导览员 {p}\n语言：普通话", "文件共享给了{p}和{double}", "{p}刚查看了这份合同",
    ],
    "organization": [
        "核准名称为{firm}", "项目归属：{short}", "{school}迎来新生报到日",
        "这是{office}的公开答复。", "{firm}即将启动新一轮融资", "招聘单位\n{short}（校招）",
        "出具证明的机构是{institute}", "您在{clinic}的报告可查阅了", "{bank}为本次活动提供支持",
        "接收实习生单位：{firm}", "{short}和{short}已达成合作意向。", "办证请咨询{office}",
        "活动预告｜走进{school}", "电子处方来源 {clinic}", "中标公告\n第一候选人：{firm}",
    ],
    "address": [
        "办事地点详见下方\n{floor}", "配送范围新增{county}。", "上车点　{lane}",
        "会务组设在{floor:break}，欢迎来访", "入户调查\n所在住户 {estate}", "电费缴纳地点：{unit}",
        "合同中记载的住所为\n{full:break}", "门店位置参考：{county}", "车位登记\n所属住宅：{estate}",
        "包车去{rural}接人", "房东发来的地址\n{full:break}", "快递请寄到单位：{floor}",
        "原籍信息\n户口地址 {rural}", "外卖常用地址：{lane}", "这是我家：{unit}。",
    ],
    "ecommerce": [
        "店铺公告\n由{short}直营，请放心下单", "团购配送名单\n{p} / {unit}", "返修收件信息\n{double}\n{floor:break}",
        "确认付款给{firm}", "订单申诉由{p}提交", "本单已由{long}代买",
        "☑ 已选收货信息\n{full:break}\n{dot}", "商家资质\n注册主体 {firm}", "优惠券由{short}发放。",
        "默认发票信息\n{firm}\n专票", "本次送货上门至{estate}", "抢购成功！请{p}留意短信。",
        "地址超区：{rural}", "订购者：{p}\n提货人：{double}", "由{short}提供次日达服务",
    ],
    "courier": [
        "查件记录\n本票已转由{p}配送", "新运单\n{county}\n前台交给{long}", "司机已到{lane}，请下楼。",
        "转寄给{double}，地址不变", "凭证：{p}已亲自取走", "快件退回商家：{firm}",
        "揽件范围调整为{rural:break}", "明日上门取退货\n{estate}\n寄件客户 {dot}", "托运人{p}已付款",
        "改址成功！包裹将寄送至\n{full:break}", "仓库发件方｜{short}", "送至单位\n{floor:break}\n请先通知{p}",
        "收货联系姓名为{double}", "本次装车地点：{county}", "请{p}到{unit}领取",
    ],
    "chat": [
        "要不问一下{double}？", "20:31\n{p}：到公司记得报平安", "给{long}发段语音吧",
        "🌙 {p} 邀你参加会议", "周四我们去参观{short}", "下个月我搬到{estate}了",
        "发一下单位名\n{firm}", "想请{dot}做个翻译", "我和{p}是{school}的校友。",
        "去{clinic}要先预约吗", "这份文件是{p}写的", "楼下等我\n{unit}",
        "麻烦定位到这里📌\n{floor:break}", "{short}那边回电话了吗", "组长是{p}，副组长是{double}",
    ],
    "bank": [
        "活期明细\n对手方 {firm}\n货款", "请向{p}支付费用", "承兑票据\n出票机构：{bank}",
        "企业账户操作员已设为{double}", "本次还款人为{long}", "退款摘要｜{short}原路退回",
        "变更函邮寄地点\n{full:break}", "柜面受理银行 {bank}\n客户姓名 {dot}", "服务费由{firm}承担。",
        "还贷申请资料\n借款人 {p}\n家庭地址 {rural}", "资金划拨至{short}", "代发清单\n{p} 和 {p} 已到账",
        "银行回执\n汇出行 {bank}", "学费扣款 {school}\n学生 {p}", "银行卡寄达地\n{lane}",
    ],
    "form": [
        "员工档案\n劳动合同签署方 {firm}", "登记页面\n紧急联络对象 {dot}", "志愿者信息\n服务地区 {rural}",
        "学校/单位　{school}\n填表人　{p}", "通行审批\n到访位置 {floor:break}", "报修登记 {estate}\n申请人 {p}",
        "临时住宿证明\n{long}住在{unit}", "收款信息登记表\n银行全称 {bank}", "出生登记\n接生机构：{clinic}",
        "填写所属部门的上级单位\n{office}", "家庭情况\n配偶姓名 {double}", "抬头信息\n客户公司：{short}",
        "意见征询表\n本人姓名 {p}", "证件回寄地点\n{full:break}", "资质核验\n委托机构 {institute}",
    ],
    "terminal": [
        'trace: account.label={p}', 'dispatch -> {county}', 'D/print 受理方 {office}',
        'filter[key]: {short} matched', 'order.save() operator={double}', 'record #7\nclient={firm}\nhandler={p}',
        'queue.add: {dot}, {unit}', 'event=签收 signer={long}', 'warn: local map miss\n{lane}',
        '$ lookup --company "{firm}"', 'result[0].location={estate}', 'log: {clinic} 预约失败',
        'daily.csv :: {p}, {bank}', '✓ imported: {school}', 'DEBUG changedBy={p}, approver={p}',
    ],
    "mixed": [
        "Recipient / 接收人 {dot}", "See you at {school} tomorrow!", "Project Lead: {double} (CN)",
        "Invoice attached — {firm}", "Home Base\n{estate}", "Notice from {office}，请查阅",
        "💼 {p} joined the channel", "Account: {short}\n交易类型 Transfer", "Destination: {rural}",
        "Partner profile\n{firm} / China", "Reception Desk @ {floor:break}", "Interview with {long} 访谈记录",
        "Note by {p} re: {short}", "Return to sender\n{p}，{lane}", "Audit OK · {institute}",
    ],
    "ocr": [
        "开 票 企业名称\n{firm:noise}", "寄件方姓各：{p:thin}", "档案地扯 {rural:thin}",
        "联 系 方\n{short:thin}\n{double:thin}", "户藉地址\n{full:break}", "派送楼棟 {estate:noise}",
        "单位公章\n{firm:thin}", "签收姓 名　{long:thin}", "说 明：送至\n{floor:break}",
        "联糸人 {dot:thin}", "企业地 址：{county:noise}", "供货方名祢\n{firm:break}",
        "接收人員\n{p:thin}\n{unit:thin}", "学 籍：{school:thin}", "签约公可\n{firm:noise}\n法人 {p}",
    ],
}

DECOYS = {
    "person": "名片尚未完善 收款人称呼 查看同名用户 员工信息不公开 联系电话待填写 邀请对象不可用 请输入对方姓名 其他家庭成员 昵称编辑完成 未分配接待人员",
    "organization": "公司注册须知 事业单位报考条件 学校名称不详 医院科室列表 集团采购须知 银行工作日安排 民营企业认证 区政府办事时间 法人单位核验中 个体工商户登记",
    "address": "未录入家庭住址 区域选择器 当前坐标不可用 地址信息加密保存 楼号和单元号 详细地址已屏蔽 街道名称太长 门牌查找失败 切换常驻城市 地址簿导入",
    "ecommerce": "发票开具失败 更换订单收件方 商家暂未营业 送达时间待定 商品退换政策 物流费用已退还 企业用户登录 收货信息管理 店铺资质核验中 订单备注修改成功",
    "courier": "快递单号无效 预约寄件成功 寄送重量已更新 仅支持同城配送 联系收件人失败 末端派送中 我需要上门自取 派送方式已更改 包裹等待签收 仓库暂停发货",
    "chat": "请在群里改下姓名 新单位怎么样 我马上到门口了 听说你搬新家了 还在学校呢 我们在老地方等你 家里有人吗 地址就用上次的 联系人发我一下 到宿舍后给我消息",
    "bank": "收款人名册维护 账户昵称为空 单位客户请走柜台 转账功能维护 银行卡号已隐藏 查看附近营业厅 持卡人信息查询 自动扣款授权 请选择转入银行 暂无此账户流水",
    "form": "申请人自行填写 户名与证件不符 住院证明上传 姓名只支持中文 联系人信息不完整 用人单位待定 请选择所在区县 出生地可留空 姓氏字段未填写 院校编号查询",
    "terminal": "account.name=unset memberCount=0 staff_name:NULL 读取收件地址失败 org.disabled=true findUser:none 机构未映射 geocode_failed owner_list:[] 公司信息未同步",
    "mixed": "Profile资料未更新 Company选择列表 请补全Address User字段缺失 Org单位信息 Location服务未开启 Billing无记录 Recipient未设置 School选择器 Email地址错误",
    "ocr": "姓各巳隐藏 邮寄地止未填 联系方试 单位仝称 地圵不完整 手写签宇 姓名检杳中 校名待确人 注冊单位 收件仄签名",
}
CONTROLS = [
    ("发件人地址 户籍所在地 送货楼栋 楼层房号 门店地址", "请在地图中标记 须重新填写 系统未收录 格式有误 仅用于配送"),
    ("付款人姓名 联络人姓名 员工姓名 监护人姓名 联系人昵称", "待用户确认 未授权访问 信息已删除 默认隐藏 请不要留空"),
    ("开户银行 就读学校 用人单位 医疗机构 签发机关", "暂无记录 请从列表中选择 名称未公开 变更申请中 可通过关键字搜索"),
    ("单位全称 家庭地址 姓名字段 企业简称 街道办名称", "保存失败 已从表单移除 字数受限 禁止粘贴 系统自动回填"),
]

# Draw from different generators. Additional name combinations extend sparse pools.
SECOND = {
    "p": "name", "double": "double", "dot": "ethnic", "firm": "firm", "short": "short",
    "school": "school", "clinic": "hospital", "office": "agency", "bank": "bank", "institute": "public",
    "full": "home", "floor": "desk", "rural": "village", "estate": "room", "unit": "compound",
}
FIRST = {
    "firm": "c", "short": "s", "bank": "b", "school": "u", "clinic": "h", "office": "g", "institute": "e",
    "full": "f", "floor": "w", "rural": "r", "estate": "k", "unit": "m",
}


def draw(rng, tag, mode):
    source = rng.randrange(3)
    if mode:
        return holdout_final.sample(rng, tag, mode)
    if tag == "dot" and source == 0:
        first = rng.choice("艾米娜 祖丽菲亚 阿斯兰 艾尼瓦尔 玛依拉 艾海提 美合日 罗拉 阿依夏木 阿迪拉".split())
        last = rng.choice("伊明 哈力木 赛买提 木合塔尔 尼扎木 吐尔地 萨依提 吾买尔 亚库甫 达吾提".split())
        kind, value = "person", first + "·" + last
    elif tag == "long" and source == 0:
        value = rng.choice("达珍 索南 扎西 次旺 旦增 央金 格桑 仁增 拉姆 旺堆".split()) + rng.choice(
            "加措 曲扎 班觉 顿珠 卓嘎 群培 旺久 西洛 益西 白姆".split())
        kind = "person"
    elif tag == "p" and source == 0:
        kind, value = "person", corpus.person(rng)
    elif tag in FIRST and source == 0:
        if FIRST[tag] in "csbuhge":
            kind, value = "organization", corpus.organization(rng, FIRST[tag])
        else:
            kind, value = "address", corpus.address(rng, FIRST[tag])
    elif tag in SECOND and source == 1:
        kind, value = holdout.entity(SECOND[tag], rng)
    else:
        return holdout_final.sample(rng, tag, mode)
    return kind, value, value


def previous_sets():
    previous = holdout_final.previous_sets()
    third = holdout_final.generate(previous)
    if sha256(holdout.encode(third)).hexdigest() != holdout_final.SHA256:
        raise ValueError("Third corpus checksum mismatch")
    return previous + third


def generate(previous):
    rng = Random(SEED)
    reserved = holdout.spans(previous)

    def build(scenario, pattern):
        text = ""
        entities = []
        for literal, tag, mode, _ in Formatter().parse(pattern):
            text += literal
            if tag is None:
                continue
            for _ in range(1000):
                category, raw, visible = draw(rng, tag, mode)
                signatures = {holdout.key(raw), holdout.key(visible)}
                if signatures.isdisjoint(reserved):
                    reserved.update(signatures)
                    break
            else:
                raise ValueError("No unused entity available")
            entities.append(dict(kind=category, start=len(text), end=len(text) + len(visible)))
            text += visible
        return dict(scenario=scenario, text=text, entities=entities)

    rows = []
    for scenario, patterns in PATTERNS.items():
        for pattern in patterns:
            rows.extend(build(scenario, pattern) for _ in range(6))
        rows.extend(build(scenario, phrase) for phrase in DECOYS[scenario].split())
    for fields, statuses in CONTROLS:
        rows.extend(build("negative", field + "：" + status) for field in fields.split() for status in statuses.split())
    rng.shuffle(rows)
    for index, row in enumerate(rows, 1):
        row["id"] = f"accept-{index:04d}"
    return rows


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=OUTPUT)
    args = parser.parse_args()
    previous = previous_sets()
    rows = generate(previous)
    counts = holdout_final.validate(rows, previous)
    payload = holdout.encode(rows)
    digest = sha256(payload).hexdigest()
    if digest != SHA256:
        raise ValueError(f"Unexpected acceptance corpus digest {digest}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(f"{len(rows)} samples, {dict(counts)}, sha256={digest}")


if __name__ == "__main__":
    main()
