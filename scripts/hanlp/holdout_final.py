#!/usr/bin/env python3
"""Final frozen blind set. Fully synthetic, for one-time evaluation only.

Offsets refer to Unicode scalar values in the displayed string, [start, end).
Noise within a span is retained. The two earlier generators are used only
to exclude earlier examples, entities and sentence patterns.
"""
from argparse import ArgumentParser
from collections import Counter
from hashlib import sha256
from pathlib import Path
from random import Random
from string import Formatter

if __package__:
    from . import corpus, holdout
else:
    import corpus
    import holdout

SEED = 180390527
SHA256 = "0e027e2f65ac7d243c03f404b9cfad788cf6fc48c0c9933ebbaaffaa5f87b684"
OUTPUT = Path(__file__).resolve().parents[2] / ".build/hanlp/v106/final.jsonl"

# Synthetic street names, organization stems and residential communities.
ROADS = """
玉衡 观澜 沙堤 玄武 雁栖 紫藤 兰亭 东洲 良辰 秦川 青枫 瑞麟 百合 碧海 素馨 同德
开阳 星港 双河 凤鸣 柳岸 南浦 朔风 复兴 月桂 清河 桐荫 春熙 南麓 白鹭 蕙兰 竹影
桂华 银杏 雨花 天际 鹿鸣 安和 玉树 海云 水岸 榆林 金穗 石桥 凌波 银湖 承德 雪松
""".split()
BRANDS = """
嘉创 春野 凌睿 锐达 天沐 和朔 皓川 嘉程 清音 蓝深 易知 本元 凌云 泰德 泉盛 东启
永和 万信 德朗 志恒 九川 宏越 光启 优瀚 慧方 汇新 众禾 晟达 鑫源 天佑 泽行 融博
璟辰 尚和 金源 世嘉 恒帆 松岩 莲华 睿弘 利成 乾丰 智景 方德 华湘 谷风 晖恒 雨禾
尚远 智索 沃达 德馨 浩扬 卓盈 尚辰 荣嘉 光远 瑞恒 久益 三耀 大禹 鹏展 广和 正霖
""".split()
ESTATES = """
溪畔 翠谷 暖阳 晨曦 星湾 银城 西岸 梅林 望舒 静雅 翠屏 御景 鹭岛 海悦 天朗 静园
云麓 山语 澄湖 锦华 新雅 梨花 春晓 金沙 东悦 清晖 云庭 天澜 青禾 颐和 瑞景 澜湾
""".split()
REGIONS = """
北京市朝阳区 天津市滨海新区 上海市闵行区 重庆市沙坪坝区 海南省三亚市吉阳区
江苏省扬州市邗江区 四川省德阳市旌阳区 广东省东莞市南城街道 广东省惠州市惠城区
浙江省温州市鹿城区 广西壮族自治区桂林市象山区 福建省泉州市丰泽区 云南省大理白族自治州大理市
陕西省咸阳市秦都区 宁夏回族自治区吴忠市利通区 辽宁省鞍山市铁东区 吉林省吉林市船营区
安徽省芜湖市镜湖区 山东省烟台市芝罘区 湖北省襄阳市樊城区 河北省保定市莲池区
山西省大同市平城区 湖南省衡阳市蒸湘区 内蒙古自治区包头市昆都仑区 新疆维吾尔自治区喀什地区喀什市
""".split()
COUNTIES = """
广西壮族自治区桂林市阳朔县 内蒙古自治区赤峰市喀喇沁旗 安徽省安庆市太湖县
湖南省湘西土家族苗族自治州凤凰县 山东省淄博市桓台县 浙江省杭州市桐庐县
江西省景德镇市浮梁县 福建省龙岩市上杭县 湖北省咸宁市通城县 重庆市巫山县
贵州省遵义市湄潭县 广东省韶关市始兴县 宁夏回族自治区中卫市海原县
""".split()
CITIES = "芜湖 保定 温州 三亚 赣州 德阳 东莞 连云港 舟山 沧州 洛阳 襄阳 常德 大庆 鞍山 扬州 丽水 绵阳 南阳".split()
SURNAMES = "曾徐贾易黄张李陈林吴杨周王萧姜赖游谢彭程方汪于刘魏姚孙徐孟江高柯丁马卢龚迟冉莫倪邱郑叶韦胡赵邓何郭罗唐熊陶蒋贺殷杜孔石廖任苏袁金邵夏周虞樊沈顾闫"
COMPOUND = "夏侯 梁丘 宇文 西门 鲜于 欧阳 司徒 皇甫 长孙 澹台 司马 慕容 上官 申屠 诸葛 南宫 独孤 令狐".split()


def make_name(rng, code):
    pick = rng.choice
    if code == "p":
        code = pick(["one"] * 3 + ["two"] * 10 + ["double", "dot", "long"])
    if code == "dot":
        first = pick("莎依拉 阿尔孜古丽 安尼瓦尔 艾克拜尔 莱丽 阿不都克力木 木尼热 阿米娜 阿依努尔 艾孜买提 哈丽玛 克里木".split())
        second = pick("阿迪力 买买提艾力 尼亚孜 沙吾提 亚森 热合木 伊斯拉木 吐尔洪 阿布都热西提 哈里克 阿山 库尔班".split())
        return first + "·" + second
    if code == "long":
        return pick("拉巴 普布 次旦 平措 丹巴 贡嘎 扎西 达瓦 旺姆 格桑 强巴 洛桑".split()) + pick(
            "卓嘎 曲吉 益西 扎巴 多杰 洛卓 罗布 旦增 嘉央 措姆 央宗 玉珍".split())
    surname = pick(COMPOUND) if code == "double" else pick(SURNAMES)
    tail = pick("维熙坤培淇辰婧欣齐南扬城婕东瑶禾琴羽铭笑璇岚畅宇桐轩硕博丰琪乐鸿辉嘉昕茜菁蕊娟娜萍婉琳奕航")
    if code == "one":
        return surname + tail
    return surname + pick("艺品秀亦慧博一含曼彦文婧佳航伟鸿晨凯超廷绍思若宇正启皓梓嘉明悦玉雅春雅海向哲雨钰铭光泽锦景星兴") + tail


def make_org(rng, code):
    pick = rng.choice
    brand = pick(BRANDS)
    city = pick(CITIES)
    if code == "firm":
        trade = pick("餐饮管理 轨道交通 材料研究 医疗器械 冷链运输 出版发行 纺织 家居用品 广告策划 工业自动化 数字科技 咨询服务".split())
        return pick([city + brand, brand + "（" + city + "）"]) + trade + pick(
            ["有限公司", "集团股份有限公司", "有限责任公司", "股份有限公司"])
    if code == "short":
        return brand + pick("能源 金融 软件 数码 汽车 地产 酒业 矿业 机械 文化 重工 文旅 药业 食品 电商 置业 环保".split())
    if code == "clinic":
        return city + "市" + brand + pick("中西医结合医院 皮肤病医院 妇产医院 医疗中心 总医院".split())
    if code == "school":
        return brand + pick("科技大学 医科大学 第一小学 附属中学 职业学院 高级中学 艺术学院".split())
    if code == "office":
        return city + "市" + brand + "区" + pick("应急管理局 商务局 农业农村局 文化和旅游局 审计局 卫生健康委员会".split())
    if code == "institute":
        return city + "市" + brand + pick("博物馆 商会 工程研究所 公证处 文学社 律师事务所 检测实验室".split())
    if code == "bank":
        return brand + pick(["银行", "农村信用合作联社", "农村合作银行"]) + pick(["", city + "支行", pick(ROADS) + "分理处"])
    raise ValueError(code)


def make_place(rng, code):
    pick, n = rng.choice, rng.randint
    if code == "rural":
        return (pick(COUNTIES) + pick(ROADS) + pick(["乡", "镇"]) + pick(ESTATES) +
                pick(["村", "社区"]) + f"{n(1, 16)}组{n(1, 80)}号")
    area = pick(REGIONS)
    road = pick(ROADS) + pick(["支路", "大道", "中街", "北路", "南巷", "路", "东街"])
    gate = road + f"{n(1, 688)}号"
    garden = pick(ESTATES) + pick("小区 里 花苑 华庭 世家 家园 城 公寓".split())
    flat = f"{n(1, 26)}{pick(['栋', '幢', '号楼'])}{n(1, 4)}单元{n(1, 18)}0{n(1, 9)}室"
    if code == "full":
        return area + gate + garden + flat
    if code == "county":
        return pick(COUNTIES) + pick(ESTATES) + "街道" + gate
    if code == "lane":
        return area + road + f"{n(1, 160)}弄{n(1, 19)}号{n(1, 6)}0{n(1, 8)}室"
    if code == "floor":
        return area + gate + pick(ESTATES) + pick(["大楼", "产业园", "大厦"]) + f"{pick('ABCE')}座{n(1, 22)}层"
    if code == "estate":
        return garden + pick("东西南北") + "区" + flat
    if code == "unit":
        return gate + garden + f"{n(1, 12)}号楼{n(1, 12)}0{n(1, 6)}室"
    raise ValueError(code)


def sample(rng, code, mode):
    if code in {"p", "double", "dot", "long"}:
        kind, raw = "person", make_name(rng, code)
    elif code in {"full", "county", "rural", "lane", "floor", "estate", "unit"}:
        kind, raw = "address", make_place(rng, code)
    else:
        kind, raw = "organization", make_org(rng, code)
    value = raw
    if mode == "break":
        pos = rng.randint(len(raw) // 3, len(raw) * 2 // 3)
        value = raw[:pos] + "\n" + raw[pos:]
    elif mode == "thin":
        points = rng.sample(range(1, len(raw)), min(len(raw) - 1, rng.randrange(1, 4)))
        value = "".join((rng.choice([" ", "　"]) if i in points else "") + c for i, c in enumerate(raw))
    elif mode == "noise":
        changes = {"市": "巿", "公": "厶", "有": "冇", "号": "昊", "1": "I", "0": "O", "室": "空", "园": "囩"}
        idx = rng.choice([i for i, c in enumerate(raw) if c in changes])
        value = raw[:idx] + changes[raw[idx]] + raw[idx + 1:]
    elif mode:
        raise ValueError(mode)
    return kind, raw, value


# Fifteen separate constructions per scenario, six independent draws each.
PATTERNS = {
    "person": [
        "预约成功，接待人是{p}", "名片夹\n{p}  产品经理", "把回执交给{double}保管", "参会名单：{p} / {p}",
        "你好！我是{long}。", "联系人已更新为{dot}", "值日安排\n早班 {p}　晚班 {p}", "{double}申请添加您为好友",
        "本页由{p}编辑", "来宾 {p} 已签到", "入职推荐人（选填）\n{p}", "【代办】请{p}接洽", "来电显示　{dot}",
        "轮到{p}发言了", "👤 资料卡：{long}（同事）",
    ],
    "organization": [
        "{firm}拟公开招聘。", "下单主体｜{firm}", "本刊采访了{short}的创始团队", "认真听取{office}的意见",
        "学籍档案存放在{school}", "合作品牌：{short}、{short}", "{institute}主办的展览已开幕", "挂号记录\n指定机构 {clinic}",
        "请到{bank}办理。", "中选单位为{firm}", "【{short}】售后进度已更新", "实习基地 {clinic}",
        "转发：{office}办事指南", "校友会 · {school}", "{firm}获评年度优秀企业",
    ],
    "address": [
        "面试请到{floor}报到", "地址标签：老家\n{rural}", "系统推荐路线\n终点 {county}",
        "钥匙放在{estate}。", "包裹转寄地为{full:break}", "参观地点设在{lane}", "住宅信息\n门牌地址 {unit}",
        "家庭档案\n新住址 {full:break}", "服务网点迁址至{floor:break}。", "地图纠错\n正确位置为{county}",
        "周末上门：{estate}", "证件登记地址（原址）\n{rural}", "🏠 {lane}（默认）",
        "回访目的地：{unit}", "通勤终点已设为{full:break}",
    ],
    "ecommerce": [
        "积分兑换成功\n礼品将寄往{lane}", "店铺运营方\n{firm}\n企业资质已核验", "拼单发起人是{p}",
        "代付请求来自{double}", "提货人凭证\n{dot}　已核验", "经营者 {firm}\n仓库 {floor:break}",
        "开票资料已保存\n抬头：{short}", "确认换新\n{p}，{estate}", "本次由{short}提供保修。",
        "订单收件信息\n{long}\n{full:break}", "缺少商品请联系{p}补发", "团长 {p}\n团购点 {unit}",
        "商家转账给{p}，退款已完成", "本店可配送到{rural}", "礼品卡受赠人　{double}",
    ],
    "courier": [
        "发货仓：{floor}\n揽收成功", "包裹将由{short}负责派送", "取件人变更为{dot}，已通知快递员",
        "新面单\n{full:break}\n请交{p}", "投递记录：邻居{p}代签", "地址有误，请转投{lane}",
        "取货安排\n{county}\n联系人是{double}", "收货码已发送给{long}", "请勿放快递柜，送上楼\n{estate}",
        "货物收讫\n签章单位 {firm}", "今日派送\n{p}（收）\n{rural}", "配送员{p}已到达{unit}",
        "商家寄回地址\n{floor:break}\n售后部", "代寄申请人：{p}", "地址二次确认\n{full:break}，工作日送达",
    ],
    "chat": [
        "14:28 {p}\n你把行程表发我", "我问问{double}有没有空", "下班来{estate}接我吧", "🧑‍🔧 @{p} 辛苦啦",
        "昨天跟{long}一起吃饭了", "请假去{clinic}一趟", "我女儿今年上{school}了", "快把这条消息转给{dot}！",
        "办公室就在这栋楼👇\n{floor:break}", "你认识{short}的人吗", "{p}退出了群聊", "转告{p}别忘带伞🌂",
        "听说{p}去了{short}", "导航搜这个就行\n{county}", "发起群通话\n{p}、{double}正在通话",
    ],
    "bank": [
        "快捷支付签约商户｜{short}", "转存成功\n经办网点 {bank}", "{p}向您发起一笔收款",
        "还款确认\n主借人 {double}\n共同借款人 {p}", "交易渠道：柜台\n受益人 {dot}", "结算账户所属企业\n{firm}",
        "本月工资来自{firm}。", "对账单投递至\n{full:break}", "缴费回执\n缴费单位 {school}\n缴费人 {p}",
        "银企签约 {bank} ⇄ {short}", "汇入方为{p}，已入账。", "开户信息复核\n常居地 {rural}",
        "付款凭证\n柜员 {long}\n所属网点 {bank}", "还款提醒由{bank}发送", "预留工作地址 {floor:break}",
    ],
    "form": [
        "应聘表\n曾就职于 {firm}", "医生信息\n执业地点：{clinic}\n医师：{p}", "联系资料\n家庭成员 {double}",
        "申请人居住地\n{full:break}", "常用寄件人　{dot}　默认", "车辆登记\n车主 {p}\n居所 {unit}",
        "机构信息核验\n主管部门 {office}", "任职证明\n{p}现任职于{short}", "报名表\n推荐学校 {school}",
        "参展单位 {firm}\n负责人 {long}", "寄宿信息\n家庭所在地 {county}", "保险受益人变更\n{p} 改为 {p}",
        "实习证明由{institute}出具", "收票资料\n单位简称 {short}\n送票至 {floor}", "登记人签名：{p}",
    ],
    "terminal": [
        'task=04 actor:{p} accepted', 'curl-output: merchant={short}', 'staff[2].displayName={double}',
        'report -> {firm}\nresult=pass', 'sender={dot}\ndest={rural}', 'checkout: 城市配送\n到达 {lane}',
        'queue status: {p} 等待中', 'NOTICE [合同] 甲方={firm}', 'csv 行 5\n{short},{p},有效',
        'cache HIT -> recipient:{long}', '记录已写入：{clinic}', 'log | unit={office} | done',
        'locate() returned\n{estate}', 'task assigned to {p} at 10:20', '>>> 项目成员：{p} + {p}',
    ],
    "mixed": [
        "Dear {p}，附件请查收", "Payee {double}\n金额 RMB 30", "Badge issued to {dot}", "From {short} with thanks",
        "Site visit @ {floor:break}", "HR通知：{firm} 正在招聘", "New address saved\n{unit}", "Terms by {institute}",
        "Reply to {p} / 技术支持", "Welcome aboard，{long}！", "Maker: {firm}\n原产地 CN", "Powered by {short}",
        "Follow-up：{p} will call you.", "Meeting point\n{county} (West Gate)", "Employer name / {school}",
    ],
    "ocr": [
        "姓 名 栏  {p:thin}", "来访人員\n{double:thin}", "邮 寄 地 止\n{full:break}", "发货仓厍　{floor:noise}",
        "申报公同　{firm:noise}", "单位全称（盖章）\n{firm:break}", "供货单 位 {short:thin}",
        "送 达 地 {rural:thin}", "居住地阯：{unit:noise}", "签收 入 {dot:thin}", "联絡人 {long:thin}\n单位 {firm:noise}",
        "发 票 信 息\n{firm:thin}", "供电地 址\n{lane:break}", "姓各 {p:thin}　学校 {school:thin}",
        "工 作 场 所\n{floor:break}\n接洽入 {p}",
    ],
}

DECOYS = {
    "person": "名字太短 无备注好友 接待人待分配 同名联系人合并 通讯录为空 真名暂不公开 员工姓名已脱敏 默认头像 来电未识别 联系人匹配失败",
    "organization": "大学生就业指导 民营医院服务标准 政府采购平台 学院奖学金申请 银行从业考试 公司制企业 请选择所属学校 律师事务所管理办法 企业年报公示 商会会员注册",
    "address": "楼号和门牌不能留空 小区道路请慢行 城乡居民服务 请选择乡镇街道 地区代码有误 地址需具体到户 搜索附近门店 楼栋名称未找到 更换常住城市 当前未保存地址",
    "ecommerce": "礼品卡余额 售后客服已接入 店铺已关门 暂不支持货到付款 优惠券明日到期 收件信息同步失败 发票尚未开具 修改配送区域 验证买家身份 赠品无须退回",
    "courier": "快件已消毒 请检查收件人称谓 运送途中 配送时段可调整 代收点暂未营业 快递员正在路上 已安排再次投递 仅限本人取货 退货面单失效 无需填写发件地址",
    "chat": "我刚到楼下 有人要拼单吗 你的公司在哪儿 记得发个定位过来 帮忙联系下前台 群名称修改成功 先把姓名发过来吧 别忘了带工牌 需要寄到哪栋楼 打车到东门就行",
    "bank": "手机银行维护中 存款利率公告 未绑定工资卡 银行网点筛选 汇款方待确认 电子渠道转账 贷款合同查询 对公支付限额 银行预留信息变更 银行卡已挂失",
    "form": "推荐人可不填 证件姓名不匹配 工作年限选择 单位请填写全称 住所信息待修改 户口簿首页 同意隐私声明 请勿填写简称 是否为本地户籍 监护人关系待核实",
    "terminal": "job.status=skipped worker=NULL account_holder=empty 读取户名出错 区域代码不匹配 unknown_branch receiver_count:0 route=default 企业ID格式错误 terminal:无活动窗口",
    "mixed": "Owner尚未绑定 School字段错误 Address待验证 Cancel取消配送 Province未选择 Name长度超限 Identify机构类型 Search联系人员 Merchant为空 Branch查询失败",
    "ocr": "填表入签字 住宅地扯 姓各不能为空 公可简秤 家庭主址 种类代玛 单位名祢 受益入信息 收贷地址 脉络识別中",
}

# Negative controls contain role and location words but no identifying referent.
CONTROLS = [
    ("关联公司 结算网点 学籍单位 驻地医院 代理机构", "信息获取失败 名录更新中 查询入口 未完成备案 已加入筛选项"),
    ("紧急联系人 法定代表人 项目负责人 参会嘉宾 申请代理人", "未指定 名单已清空 身份核验中 信息需要补录 请从通讯录选择"),
    ("取件地点 证件住址 办公地址 仓库位置 安装地点", "无法定位 编辑后生效 不支持自动识别 将在提交后隐藏 仅对服务人员展示"),
    ("银行名称 学校简称 联系人称呼 省市区名称 街道名称", "用词不规范 请去掉前后空格 已设为必填 输入内容太长 该字段不可见"),
]


def previous_sets():
    original = corpus.generate()
    followup = holdout.generate(original)
    for group, checksum in ((original, corpus.HOLDOUT_SHA256), (followup, holdout.SHA256)):
        if sha256(holdout.encode(group)).hexdigest() != checksum:
            raise ValueError("Earlier corpus checksum mismatch")
    return original + followup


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
                category, raw, visible = sample(rng, tag, mode)
                identifiers = {holdout.key(raw), holdout.key(visible)}
                if identifiers.isdisjoint(reserved):
                    reserved.update(identifiers)
                    break
            else:
                raise ValueError("Entity pool exhausted")
            entities.append(dict(kind=category, start=len(text), end=len(text) + len(visible)))
            text += visible
        return dict(scenario=scenario, text=text, entities=entities)

    rows = []
    for scenario, patterns in PATTERNS.items():
        for pattern in patterns:
            rows.extend(build(scenario, pattern) for _ in range(6))
        rows.extend(build(scenario, item) for item in DECOYS[scenario].split())
    for fields, statuses in CONTROLS:
        rows.extend(build("negative", field + "：" + status) for field in fields.split() for status in statuses.split())
    rng.shuffle(rows)
    for index, row in enumerate(rows, 1):
        row["id"] = f"final-{index:04d}"
    return rows


def validate(rows, previous):
    texts = {holdout.key(r["text"]) for r in rows}
    assert len(rows) == len(texts) == len({r["id"] for r in rows}) == 1200
    assert texts.isdisjoint(holdout.key(r["text"]) for r in previous)
    assert holdout.spans(rows).isdisjoint(holdout.spans(previous))
    assert {holdout.template_key(r) for r in rows}.isdisjoint(holdout.template_key(r) for r in previous)
    assert len({holdout.template_key(r) for r in rows if r["entities"]}) == 165
    assert Counter(r["scenario"] for r in rows) == {s: 100 for s in [*PATTERNS, "negative"]}
    assert Counter(r["scenario"] for r in rows if r["entities"]) == {s: 90 for s in PATTERNS}
    counts = Counter()
    for row in rows:
        text = row["text"]
        assert len(text) <= 78 and sum((len(line) + 24) // 25 for line in text.splitlines()) <= 4
        end = 0
        for e in row["entities"]:
            start, stop = e["start"], e["end"]
            span = text[start:stop]
            assert end <= start < stop <= len(text) and span == span.strip()
            counts[e["kind"]] += 1
            end = stop
    assert len(holdout.spans(rows)) == sum(counts.values())
    return counts


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=OUTPUT)
    args = parser.parse_args()
    previous = previous_sets()
    rows = generate(previous)
    counts = validate(rows, previous)
    payload = holdout.encode(rows)
    digest = sha256(payload).hexdigest()
    if digest != SHA256:
        raise ValueError(f"Unexpected final corpus digest {digest}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(f"{len(rows)} samples, {dict(counts)}, sha256={digest}")


if __name__ == "__main__":
    main()
