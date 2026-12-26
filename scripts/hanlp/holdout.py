#!/usr/bin/env python3
"""Build the independent v106 Chinese privacy evaluation set. Never use for tuning.

Synthetic text and invented entity combinations. Place prefixes use familiar
geographic names. Annotation uses half-open Unicode scalar offsets including
internal OCR errors, spaces and line breaks. No recognizer or model is invoked.
"""
from argparse import ArgumentParser
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
from random import Random
from string import Formatter
import unicodedata

if __package__:
    from . import corpus
else:
    import corpus

WORK = Path(__file__).resolve().parents[2] / ".build/hanlp"
SEED = 106731594
SHA256 = "0955a113804430b3f660749bea8e6ce46c226368f4181426a1ebf8d42e473941"
STEMS = """
竹韵 云栈 东篱 白沙 橘洲 泠泉 砚溪 合辰 绮梦 长林 松涛 叠翠 庆宁 书桐 水杉 云禾
闻笛 鲸湾 霁月 西林 松泉 景隆 月岭 观山 林溪 朝晖 扬帆 流霞 飞鸿 金禾 木樨 云图
明沙 华茂 启隆 南湖 陶然 汐岸 琴川 朗星 乐安 漫江 星榆 远见 书院 山岚 青鸟 丹霞
清渚 岭南 凯越 春晖 朗月 锦帆 智海 仲夏 铭远 杉木 翡翠 灯塔 逸林 秋云 听风 青帆
""".split()
AREAS = """
北京市西城区 上海市浦东新区 天津市南开区 重庆市渝北区 广东省佛山市禅城区 广东省珠海市香洲区
江苏省常州市天宁区 江苏省无锡市滨湖区 山东省济南市历下区 浙江省宁波市鄞州区 陕西省宝鸡市渭滨区
辽宁省沈阳市沈河区 福建省福州市仓山区 海南省海口市龙华区 四川省绵阳市涪城区 山西省太原市小店区
宁夏回族自治区银川市兴庆区 青海省西宁市城西区 甘肃省兰州市七里河区 贵州省遵义市红花岗区
黑龙江省大庆市萨尔图区 云南省曲靖市麒麟区 河南省洛阳市洛龙区 湖北省宜昌市西陵区
""".split()
RURAL = """
福建省漳州市南靖县 山东省临沂市沂南县 云南省红河哈尼族彝族自治州建水县 山西省晋中市平遥县
江苏省盐城市射阳县 湖北省黄冈市红安县 吉林省延边朝鲜族自治州安图县 四川省乐山市夹江县
浙江省绍兴市新昌县 广东省惠州市博罗县 安徽省宣城市泾县 湖南省衡阳市衡南县
""".split()
CITIES = "佛山 常州 济南 珠海 福州 太原 无锡 南通 西宁 合肥 嘉兴 沈阳 兰州 济宁 南昌 桂林 中山".split()
COMPOUND = "公孙 司空 端木 长孙 闻人 仲孙 司马 欧阳 夏侯 司徒 尉迟 诸葛 令狐 鲜于 慕容".split()
PERSON = {"name", "double", "ethnic"}
ORG = {"firm", "short", "school", "hospital", "bank", "agency", "public"}
ADDRESS = {"home", "desk", "village", "street", "room", "compound"}


def entity(tag, rng):
    pick, n = rng.choice, rng.randint
    if tag in PERSON:
        variant = pick(["single", "plain", "plain", "plain", "double", "ethnic"]) if tag == "name" else tag
        if variant == "ethnic":
            return "person", pick("阿孜古丽 努尔兰 阿尔曼 茹克娅 阿迪力 沙依拉 海日古丽 哈斯木 阿娜尔 苏丽耶 赛买提 吾拉木".split()) + "·" + pick(
                "伊斯马依力 伊敏 马合木提 阿西木 伊力亚斯 艾则孜 依布拉音 哈森 阿木提 热西提 艾拜都拉 吾买尔 阿卜杜热合曼".split())
        surname = pick(COMPOUND) if variant == "double" else pick(
            "陆施邵段顾朱严曹葛卢许薛郝骆何杜廖单鲍汤宋俞汪龙邹焦邢萧程袁钟韩陈王杨黄徐范杨谢蒋陈赵马张李林高唐沈")
        given = pick("琪洋瑞悦鹏宇涵凯昊琳骏帆扬燕慧博艺涵璟诚源瑞雯波姗薇彬笑")
        if variant != "single":
            given = pick("晓诗梦妙卓馨佳宛长承鸣晓博知明佩俊雨宇廷皓睿少新小涛月涵可彦学逸霖昊毅") + given
        return "person", surname + given
    stem = pick(STEMS)
    if tag in ORG:
        city = pick(CITIES)
        if tag == "firm":
            industry = pick("精密制造 文化创意 空间设计 供应链管理 电子商务 汽车配件 机械设备 软件 健康管理 翻译服务".split())
            result = city + stem + industry + pick(["有限公司", "股份有限公司", "有限公司", "有限合伙企业"])
        elif tag == "short":
            result = stem + pick("电气 实业 保险 云服 投资 航运 控股 互联 创投 证券 教育 财险".split())
        elif tag == "bank":
            result = stem + pick(["银行", "农商银行", "村镇银行"]) + pick(["", city + "分行", pick(STEMS) + "路支行"])
        elif tag == "school":
            result = stem + pick("理工大学 财经大学 第二中学 中等职业学校 双语小学 幼儿园".split())
        elif tag == "hospital":
            result = city + "市" + stem + pick("人民医院 口腔医院 社区卫生服务中心 骨科医院 眼科医院".split())
        elif tag == "agency":
            result = city + "市" + stem + "区" + pick("统计局 交通运输局 税务局 人力资源和社会保障局 司法局".split())
        else:
            result = city + "市" + stem + pick("图书馆 科学技术协会 社会工作服务中心 艺术团 规划设计院".split())
        return "organization", result
    if tag not in ADDRESS:
        raise ValueError(tag)
    prefix = pick(AREAS)
    street = stem + pick("西路 南路 中路 南街 横街 胡同".split()) + str(n(2, 760)) + "号"
    building = pick(STEMS) + pick(["雅苑", "小区", "公馆", "名邸", "花城", "家属院"])
    room = f"{n(1, 20)}{pick(['栋', '幢', '号楼'])}{n(1, 5)}单元{n(1, 23)}0{n(1, 8)}室"
    if tag == "home":
        return "address", prefix + street + building + room
    if tag == "street":
        return "address", prefix + pick(STEMS) + "街道" + street + "附" + str(n(1, 9)) + "号"
    if tag == "desk":
        office = pick(STEMS) + pick(["创意园", "大厦", "国际中心", "科创园"])
        return "address", prefix + street + office + f"{pick('ABCD')}座{n(1, 22)}0{n(1, 5)}室"
    if tag == "village":
        return "address", pick(RURAL) + stem + pick(["镇", "乡"]) + pick(STEMS) + f"村{n(1, 12)}社{n(1, 88)}号"
    if tag == "room":
        return "address", building + room
    return "address", street + building + f"{pick('一二三')}期{n(1, 15)}栋{n(1, 24)}0{n(1, 8)}房"


def observe(raw, mode, rng):
    if not mode:
        return raw
    if mode == "split":
        k = rng.randint(len(raw) // 3, len(raw) * 2 // 3)
        return raw[:k] + "\n" + raw[k:]
    if mode == "gap":
        step = 1 if len(raw) <= 6 else rng.choice([2, 3, 4])
        return rng.choice([" ", "　"]).join(raw[i:i + step] for i in range(0, len(raw), step))
    if mode == "error":
        pairs = {"司": "可", "业": "並", "行": "衍", "室": "宝", "市": "巿", "号": "另", "楼": "搂", "区": "凶"}
        k = rng.choice([i for i, ch in enumerate(raw) if ch in pairs])
        return raw[:k] + pairs[raw[k]] + raw[k + 1:]
    raise ValueError(mode)


PATTERNS = {
    "person": [
        "工单已转交给{name}。", "紧急联系人　{double}（家属）", "到访登记｜{ethnic}", "由{name}核对原件",
        "{name}向你发送了名片", "请{name}和{double}到前台。", "服务顾问 / {name}", "成员变动\n新加入：{name}",
        "📞 {name} 的未接来电", "员工名录\n{ethnic}　设计组",
    ],
    "organization": [
        "委托方为{firm}，期限三年。", "战略伙伴｜{short}", "承办机构\n{public}", "补贴由{agency}发放",
        "参访{school}的实验基地", "{hospital}开放线上预约", "本期专访：{short}董事长",
        "供应商变更为{firm}", "{bank}调整营业时间", "联合出品\n{short} × {short}",
    ],
    "address": [
        "房屋坐落于{home:split}", "变更后的营业场所\n{desk}", "寄往老家：{village}", "通行证地址　{street}",
        "维修地点：{room}\n时间待定", "常用地点 ①\n{compound}", "迁入地为{home:split}。", "办事大厅搬至{desk:split}",
        "户籍所在地｜{village}", "自取请至{street}侧门",
    ],
    "ecommerce": [
        "退款将退给{name}，原路返回", "订单留言\n发到{compound}，谢谢", "采购申请人 {double}\n供货商 {firm}",
        "本店由{short}经营。", "换货申请\n{ethnic} 收\n{home:split}", "缺货通知 — {name}\n已为您保留优惠券",
        "请核对发票购买方\n{firm}", "{short}旗舰店\n客服专员：{name}", "预售订单\n默认地址 {village}",
        "预约安装\n{room}\n师傅：{name}",
    ],
    "courier": [
        "改派申请已通过\n新址：{home:split}", "投递失败，未联系到{name}", "请交{double}本人签收",
        "{short}承运\n揽件员 {name}", "运单已创建\n{ethnic} 寄至 {room}", "包裹即将送达{compound}",
        "配送异常\n目的地 {village:split}", "预约件：{firm}\n前台转{name}", "寄件地 {street}\n到付",
        "顺路送到下面的位置\n{desk:split}\n前台代收",
    ],
    "chat": [
        "刚遇见{name}，说是要出差", "他俩在{school}当过同学。", "{double}：你看下我发的图", "😄 我在{short}实习呢",
        "📍 发个定位给你\n{street:split}", "把{ethnic}拉进来吧", "👋 {name} 拍了拍 {name}",
        "转发自{short}的公众号", "晚上来我家吃饭吗？\n{room}", "和{name}约好去{hospital}了",
    ],
    "bank": [
        "转入账户名：{ethnic}", "本笔消费入账商户为{short}", "工资代发\n{firm} → {name}",
        "银行卡归属行\n{bank}", "对公结算通知\n客户 {firm}\n经手 {double}", "账单接收地址已改为\n{home:split}",
        "扣款协议\n代扣机构 {bank}\n签约人 {name}", "贷款服务网点：{bank}\n网点位置 {desk}",
        "交易备注：代{name}交费", "报销款已入账\n申请人员：{name}、{name}",
    ],
    "form": [
        "请假申请\n同意人：{name}", "访客登记表\n到访部门所属单位 {agency}", "户籍资料\n出生地 {village}",
        "参保机构 {hospital}\n参保人 {ethnic}", "通讯录新增\n姓　名 {double}\n所属企业 {short}",
        "教育经历\n就读于{school}，已毕业", "常住地（精确到室）\n{home:split}", "授权人 {name} / 受托人 {name}",
        "社团报名\n联络地址 {street}", "证件信息\n签发单位 {agency}",
    ],
    "terminal": [
        'audit[12] assignee="{name}"', '[trace] branch: {bank}', 'recipient={ethnic} / retry=1',
        'SYNC: {short} -> {firm}', 'INSERT ok\nowner: {double}\nsite: {room}', 'worker-3 > 读入机构「{public}」',
        '14:02:15 [订单] 客户 {name} 已支付', 'stderr: destination rejected\n{compound}',
        'exporter | office={desk}', 'job#23: loaded {school}\nadmin={name}',
    ],
    "mixed": [
        "Signed by {double}，请归档", "Attn. {name}\nUnit: {public}", "Current employer｜{firm}（全职）",
        "Home / 常住地址：{home:split}", "New message from {ethnic} 📨", "{short} — China R&D Team",
        "Office Location\n{desk}", "CC: {name}, {name}\nSubject: 新版计划", "Invoice for {short} 已开具",
        "Visit {hospital} at 9 AM",
    ],
    "ocr": [
        "申 请 人 姓 名\n{double:gap}", "单 位 全 称 {firm:error}", "寄达地阯\n{street:gap}",
        "开户银⾏：{bank:error}", "联 络 员 {name:gap}\n部 门 {short:gap}", "办公地止\n{desk:split}\n仅限工作日",
        "现住 址 {home:error}", "供 应 方\n{firm:split}", "收件方 {ethnic:gap}\n地址 {village:error}",
        "业 务 联系\n{firm:gap}\n{double}",
    ],
}

DECOYS = {
    "person": "请设置姓名可见范围 访客已离开 用户名已被占用 姓名示例仅供参考 不显示真实名字 重名提醒 通讯录同步失败 备注名为空 家属关系选填 昵称最多十个字",
    "organization": "公司章程下载 企业规模请选择 学校代码查询 医院就诊须知 支行名称未知 政府信息公开 集团客户专区 合作单位待定 公司法学习手册 机构认证中",
    "address": "区县下拉菜单 乡镇服务范围 地图暂不支持街景 请选择楼栋和单元 户籍地同现住址 门牌号码缺失 地址格式示范 选择常用收货地 社区名称待确认 请补充房间号",
    "ecommerce": "好评返券 发票助手 订单编号已隐藏 退换地址待补充 店铺信息维护中 企业采购入口 默认收件人 买家秀 商品规格换算 确认收货并评价",
    "courier": "快递已退回原寄地 收件人已拒收 寄件人信息已加密 请修改代收方式 派送地址待核实 网点暂停营业 电子面单生成中 请凭取件码开柜 同城急送 物流单位已变更",
    "chat": "你们俩先去吧 群主已开启全员禁言 把定位发我下 学校门口等你 对方通过了验证 老地方见 我快到小区了 你们公司放假了吗 转账已退回 👋回头再说",
    "bank": "开户地址待完善 转入账户未选择 机构代码有误 电子银行首次登录 请选择收款方 银行账单已生成 当前无转账记录 付款单位需盖章 交易对手已隐藏 分行列表加载中",
    "form": "姓名长度不符合要求 申请单位（选填） 请选择您的行业 学历信息未填写 上一步 联络地址不能为空 输入关键字查找学校 签发机关未显示 收件人同申请人 常住地址已清除",
    "terminal": "WARN:owner=unknown org_name=NULL address_count=0 city=undefined INFO:无人员记录 无法读取公司字段 name.length==0 region_id=unset [trace]路由表已更新 export|银行名称为空",
    "mixed": "Office地址未填写 Name/姓名必填 Country请选择 Account余额不足 Lookup查询公司 Contact为空 Status已更新 Region区县 Department未指定 User未登录",
    "ocr": "工 作 单 位 名 称|请填 写 姓 各|地阯未填|个入信 息|开户银⾏|户 口所在 地|楼栋単元|收件⼈未設定|地 区代 码|住宅 地 址",
}
NEGATIVE_FIELDS = "联系人姓名 代收点地址 公司简称 开户行名称 村镇名称 医院全称 合同签署人 学校名称 街道门牌号 收货单位".split()
NEGATIVE_VALUES = "暂未录入 已隐去 仅本人可见 与上次一致 请手动填写 不可修改 读取中 等待确认 不适用 检索无结果".split()


def key(value):
    return "".join(c for c in unicodedata.normalize("NFKC", value).casefold() if c.isalnum())


def template_key(row):
    text = row["text"]
    for span in reversed(row["entities"]):
        text = text[:span["start"]] + "X" + text[span["end"]:]
    return key(text)


def spans(rows):
    return {key(row["text"][e["start"]:e["end"]]) for row in rows for e in row["entities"]}


def generate(previous):
    rng = Random(SEED)
    seen = spans(previous)

    def example(scenario, pattern):
        text, entities = "", []
        for literal, tag, mode, _ in Formatter().parse(pattern):
            text += literal
            if tag is None:
                continue
            for _ in range(1000):
                kind, raw = entity(tag, rng)
                value = observe(raw, mode, rng)
                if key(raw) not in seen and key(value) not in seen:
                    break
            else:
                raise ValueError("Unique entity pool exhausted")
            seen.update([key(raw), key(value)])
            entities.append(dict(kind=kind, start=len(text), end=len(text) + len(value)))
            text += value
        return dict(scenario=scenario, text=text, entities=entities)

    rows = []
    for scenario, patterns in PATTERNS.items():
        for pattern in patterns:
            rows.extend(example(scenario, pattern) for _ in range(9))
        sep = "|" if scenario == "ocr" else " "
        rows.extend(example(scenario, item) for item in DECOYS[scenario].split(sep))
    rows.extend(example("negative", field + "：" + value) for field in NEGATIVE_FIELDS for value in NEGATIVE_VALUES)
    rng.shuffle(rows)
    for n, row in enumerate(rows, 1):
        row["id"] = f"blind-{n:04d}"
    return rows


def validate(rows, previous):
    texts = {key(row["text"]) for row in rows}
    assert len(rows) == len(texts) == len({row["id"] for row in rows}) == 1200
    assert not texts.intersection(key(row["text"]) for row in previous)
    assert not spans(rows).intersection(spans(previous))
    assert not {template_key(r) for r in rows}.intersection(template_key(r) for r in previous)
    assert len({template_key(r) for r in rows if r["entities"]}) == 110
    assert Counter(row["scenario"] for row in rows) == {s: 100 for s in [*PATTERNS, "negative"]}
    assert Counter(row["scenario"] for row in rows if row["entities"]) == {s: 90 for s in PATTERNS}
    counts = Counter()
    for row in rows:
        text = row["text"]
        end = 0
        # At most four wrapped lines even at the largest fixture font.
        assert len(text) <= 78 and sum((len(line) + 24) // 25 for line in text.splitlines()) <= 4
        for e in row["entities"]:
            start, stop = e["start"], e["end"]
            value = text[start:stop]
            assert end <= start < stop <= len(text) and value.strip() == value
            counts[e["kind"]] += 1
            end = stop
    assert len(spans(rows)) == sum(counts.values())
    return counts


def encode(rows):
    return "".join(json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n" for row in rows).encode()


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=WORK / "v106/holdout.jsonl")
    args = parser.parse_args()
    previous = corpus.generate()
    if sha256(encode(previous)).hexdigest() != corpus.HOLDOUT_SHA256:
        raise ValueError("Original corpus checksum mismatch")
    rows = generate(previous)
    counts = validate(rows, previous)
    payload = encode(rows)
    digest = sha256(payload).hexdigest()
    if digest != SHA256:
        raise ValueError(f"Unexpected holdout digest {digest}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(f"{len(rows)} samples, {dict(counts)}, sha256={digest}")


if __name__ == "__main__":
    main()
