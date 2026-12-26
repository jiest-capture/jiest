#!/usr/bin/env python3
"""Generate the frozen Jiest Chinese privacy holdout. No model or user data required.

All examples are synthetic. Administrative prefixes use common place names.
Offsets are half-open Unicode scalar indices in the observed text. Internal
whitespace and OCR substitutions belong to the entity. Labels do not nest.
Do not use the holdout for training, calibration, or recognizer development.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
from random import Random
import re

DEFAULT_PATH = Path(__file__).resolve().parents[2] / ".build/hanlp/corpus.jsonl"
SEED = 45719812
HOLDOUT_SHA256 = "b31077655e4a32f4bdf817048a91d93c16b45bcc6815479f5325624cd5951f8f"
# Airyland china-area-data v5, data.json, MIT. Only names are included.
# https://github.com/airyland/china-area-data/tree/master
# Source SHA-256 c80fb1fa1a2e6e53b987c17549328bedebadeb62ad34cdc3e928e4d1e3b09b28
PREFIXES = ["".join(line.split()) for line in """
北京市 海淀区
上海市 徐汇区
天津市 河西区
重庆市 江北区
浙江省 杭州市 拱墅区
广东省 深圳市 南山区
黑龙江省 哈尔滨市 道里区
云南省 昆明市 五华区
湖北省 武汉市 江汉区
新疆维吾尔自治区 乌鲁木齐市 新市区
内蒙古自治区 呼和浩特市 赛罕区
广西壮族自治区 南宁市 青秀区
江苏省 南京市 鼓楼区
福建省 厦门市 思明区
陕西省 西安市 雁塔区
四川省 成都市 武侯区
辽宁省 大连市 中山区
山东省 青岛市 市南区
吉林省 长春市 朝阳区
西藏自治区 拉萨市 城关区
江苏省 苏州市 吴中区
湖南省 长沙市 岳麓区
安徽省 合肥市 蜀山区
河北省 石家庄市 长安区
河南省 郑州市 金水区
广东省 广州市 天河区
江西省 南昌市 东湖区
贵州省 贵阳市 云岩区
""".strip().splitlines()]
COUNTIES = ["".join(line.split()) for line in """
浙江省 湖州市 德清县
福建省 泉州市 惠安县
四川省 成都市 金堂县
云南省 大理白族自治州 宾川县
甘肃省 兰州市 榆中县
湖北省 宜昌市 秭归县
安徽省 黄山市 休宁县
河北省 保定市 涞水县
""".strip().splitlines()]
ROOTS = """
星芒 清屏 泉溪 越景 望江 梧桐 菱波 枫华 宏舟 百川 晴岚 绿屿 海棠 远航 青石 晨露
鸿瑞 栖梧 汀兰 松柏 知远 沐风 云锦 嘉禾 远川 承光 泊云 春泽 瑞泽 瀚林 寻山 新雨
双桥 皓月 凌霄 芳洲 南溪 溪澜 澄海 龙泉 棠溪 静安 鸿桥 柳影 荷塘 嘉佑 芳林 幽兰
竹林 星桥 玉泉 盛阳 金帆 澄明 澜庭 丹枫 双桂 桃源 清荷 玉兰 翠竹 秋实 墨竹 秋浦
""".split()


def person(rng):
    pick = rng.choice
    variant = rng.randrange(20)
    if variant == 0:
        return pick("卓玛 扎西 格桑 丹增 次仁 洛桑 才让 尼玛 索朗 白玛".split()) + pick(
            "多吉 嘉措 央金 曲珍 拉姆 平措 顿珠 旺堆 仁青 德吉".split())
    if variant in (1, 2):
        return pick("古丽娜尔 阿依古丽 热依拉 艾力 迪丽娜尔 吐尔逊 艾尼 帕提曼 阿曼 阿布都拉 麦尔丹".split()) + "·" + pick(
            "买买提 依明 阿不都拉 阿里木 艾合买提 艾山 吐尔逊 热合曼 哈力克 木沙 玉素甫 艾尔肯".split())
    surname = pick("赵钱孙李周吴郑王冯陈蒋沈韩杨朱秦许何吕张孔曹金魏陶姜谢邹苏潘彭范鲁马袁唐罗薛雷贺毛汪胡徐高林邓曾程刘江石方白萧梁宋孟戴董顾夏余叶姚邱钟郭于谭欧龚")
    if variant in (3, 4):
        surname = pick("欧阳 司马 上官 诸葛 夏侯 东方 慕容 皇甫 令狐 司徒 南宫".split())
    if variant in (5, 6, 7):
        return surname + pick("明涛英兰佳燕辉敏旭玲飞娟峰晨毅丹娜静强宁悦勇莉怡斌蕾晴贤莹翔璐")
    return surname + pick("一雨可文云晓书欣子海亦千梓俊锦若心晨思沐彦安宇嘉景慧天洁明清梦美远丽雅舒星泽建志") + pick(
        "柔竹颖萱宁怡平玉清远晨华杰昕成玲博航然哲豪明阳雪辰文涛新安卓欣源洋菲岚青琳茹彤轩心悦")


def organization(rng, slot):
    pick = rng.choice
    stem = pick(ROOTS)
    city = pick("杭州 成都 广州 大连 武汉 北京 宁波 南京 天津 苏州 南宁 海口 深圳 郑州".split())
    industry = pick("智能科技 信息技术 数字传媒 物流 物联网 生物医药 环境工程 新能源 数据服务 国际贸易".split())
    if slot == "o":
        slot = pick("cccsbhuge")
    return {
        "c": city + stem + industry + pick(["股份有限公司", "有限责任公司", "有限公司", "集团有限公司"]),
        "s": stem + pick("科技 物流 传媒 数据 资本 医药 集团 建设".split()),
        "b": stem + pick(["商业银行", "银行", "农村商业银行"]) + pick(["", city + "分行", pick(ROOTS) + "支行"]),
        "h": city + "市" + stem + pick(["医院", "中医医院", "妇幼保健院", "康复医院", "儿童医院"]),
        "u": stem + pick(["大学", "职业技术学院", "师范大学", "实验中学", "外国语学校", "中心小学"]),
        "g": city + "市" + stem + "区" + pick(["人民政府", "财政局", "教育局", "民政局", "市场监督管理局"]),
        "e": city + "市" + stem + pick(["公益基金会", "行业协会", "创新研究院", "文化交流中心"]),
    }[slot]


def address(rng, slot):
    pick, n = rng.choice, rng.randint
    prefix = pick(PREFIXES)
    road = pick(ROOTS) + pick(["路", "东路", "大街", "北街", "大道", "巷"]) + str(n(1, 999)) + "号"
    block = pick(ROOTS) + pick(["小区", "花园", "苑", "新村", "家园", "公寓"])
    unit = f"{n(1, 28)}{pick(['号楼', '栋', '幢'])}{n(1, 6)}单元{n(1, 26)}0{n(1, 8)}室"
    floor = n(1, 32)
    office = pick(ROOTS) + pick(["广场", "商务大厦", "中心", "写字楼"]) + pick("ABC") + f"座{floor}层{floor}0{n(1, 9)}室"
    rural = pick(COUNTIES) + pick(ROOTS) + pick(["镇", "乡"]) + pick(ROOTS) + f"村{n(1, 15)}组{n(1, 98)}号"
    if slot == "a":
        slot = pick("fftrdwmk")
    return {
        "f": prefix + road + block + unit,
        "t": prefix + pick(ROOTS) + "街道" + road,
        "r": rural,
        "d": prefix + road,
        "w": prefix + road + office,
        "m": road + block + unit,
        "k": block + unit,
    }[slot]


# p = person, c/s/b/h/u/g/e/o = organization, remaining slots = address.
# A vertical bar represents an OCR line break.
TEMPLATES = {
    "person": [
        "联系人：{p}", "经办人 {p} 已提交申请", "收件人姓名|{p}", "{p}邀请你加入群聊",
        "值班人员：{p}、{p}", "请联系{p}确认时间。", "🧑‍💼 {p}（项目负责人）", "您好，{p}！", "签字人　{p}",
    ],
    "organization": [
        "开票单位：{c}", "付款方为{c}。", "{s}发布了季度简报", "开户行：{b}", "就诊医院 {h}",
        "在读院校|{u}", "{g}发布通知。", "本次活动由{e}主办", "{s}与{c}签订合同",
    ],
    "address": [
        "家庭住址：{f}", "请送到{r}。", "通讯地址|{t}", "办公地点：{w}", "导航前往{d}",
        "详细地址：{k}", "现居住在{m}，请登记。", "📍 {f:wrap}", "上门取件地址 {r}",
    ],
    "ecommerce": [
        "确认订单|收货人：{p}|收货地址：{f}", "电子发票|抬头 {c}|经办人 {p}",
        "📦 待发货|买家 {p}　数量 2", "退货至{a}|收件人：{p}", "商家：{s}|售后人员：{p}",
        "自提点|{t}|取件前请确认", "配送至 {f:wrap}|备注：放门口", "卖方 {c}|买方 {c}", "订单详情|由{s}发货，送至{a}",
    ],
    "courier": [
        "寄：{p}|{a}|收：{p}|{a}", "快件已由{p}签收", "派件员：{p}|派送地址：{r}",
        "收件单位：{c}|收件地址：{w}", "{p}，快递已放在{m}。", "上门取件|寄件人 {p}|{f:wrap}",
        "代收网点 {s}|代收人 {p}", "更改派送地点为{t}，谢谢", "送货到{d}，联系{p}",
    ],
    "chat": [
        "💬 {p}：我到楼下了", "请把文档转给{p}，谢谢！", "昨天 18:35|{p}：改到{a}见吧",
        "我从{s}离职了，刚入职{c}。", "👩🏽‍💻 @{p} 记得回复{p}", "明天去{h}复诊，下午再聊。",
        "群公告|在{u}门口集合。", "有人认识{p}吗？", "新地址发你啦👇|{f:wrap}",
    ],
    "bank": [
        "交易回单|付款人 {p}|收款方 {c}", "开户机构：{b}|户名：{p}", "电子账单|寄送地址 {f}",
        "转账成功|收款人：{p}|收款银行：{b}", "付款单位：{c}|开户银行：{b}", "借款人 {p}|联系地址 {a}",
        "对方户名：{s}|摘要：货款", "{b}提醒您查收本月对账单。", "汇款人 {p} → {p}　已到账",
    ],
    "form": [
        "姓名 *|{p}|工作单位 *|{c}", "单位名称：{g}|单位地址：{w}", "就诊人 {p}|医院 {h}",
        "毕业院校：{u}|真实姓名：{p}", "邮寄地址（必填）|{a}", "发票抬头 {c}|注册地址 {d}",
        "监护人姓名：{p}|学生姓名：{p}", "企业简称 {s}|联系人 {p}", "所在社区|详细地址　{k}",
    ],
    "terminal": [
        'INFO name="{p}" status=ok', 'DEBUG org="{c}"', 'ship_to={a}|state=pending',
        '[worker] user={p} team={s}', '2026-01-05 08:32:09 INFO 支付方={b}',
        'WARN 校验失败，地址字段为「{t}」', 'customer: {p}|address: {r}', '➜ 查询结果|单位 = {o}',
        'INFO 操作人[{p}] 已更新「{c}」',
    ],
    "mixed": [
        "Contact: {p} / Company: {c}", "Ship to {a} (China)", "Hello {p}，会议改到明天。",
        "Billing Address: {w}", "Account Holder {p}|Bank {b}", "PO approved by {p} from {s}.",
        "School / 学校　{u}", "Vendor：{o}（CN）", "📮 To: {p}|地址 Address: {f}",
    ],
    "ocr": [
        "姓 名：{p:space}", "公司各称：{c:typo}", "收货地扯|{f:wrap}", "收 件 人 {p:space}|地 址 {r:space}",
        "开 票 单 位：{c:wrap}", "联系入：{p}|住址：{w:typo}", "办 公 地 址 {t:space}",
        "姓各：{p}|工 作 单 位：{c:space}", "快递信 息|{f:typo}|请及時查收",
    ],
}

# Entity-like labels, UI strings, and difficult boundary cases without private data.
NEGATIVES = {
    "person": "姓名不可为空 请填写联系人 昵称已存在 未知用户 匿名访客 请输入真实姓名 本人签字 联系人已删除 收件人未填写 姓名格式错误",
    "organization": "公司名称必填 医院挂号指南 企业认证 学校列表 单位信息已更新 机构简称 政府服务 银行卡管理 暂无工作单位 学院介绍",
    "address": "请选择省市区 街道办事流程 修改收货地址 地址栏 请输入楼栋号 道路施工 城市切换 地址簿为空 小区门口 省市区县联动",
    "ecommerce": "确认订单 订单已取消 发票抬头不能为空 购物车为空 暂无收货地址 运费另计 预计明天送达 申请售后 商品详情 退货流程",
    "courier": "暂未揽收 签收成功 物流信息更新中 取件码已过期 待取件 快递柜已满 寄件须知 收件信息不完整 上门取件服务 重新选择网点",
    "chat": "明天见 你撤回了一条消息 系统消息 👍收到 在吗？ 晚安 会议改期啦 今天不用加班 周五再聊 对方正在输入…",
    "bank": "转账失败 账单下载 申请信用卡 收款人为空 开户行查询 银行营业时间 单位结算卡 汇款须知 密码错误 支付成功",
    "form": "提交成功 必填项 真实姓名不能为空 请选择单位性质 已阅读用户协议 通讯地址同上 未选择院校 暂不填写 重新提交 浏览器自动填充",
    "terminal": "INFO|加载完毕 WARN|地址未配置 DEBUG|单位测试完成 ERROR|参数缺失 HTTP|请求成功 user=null org=[] 地址解析失败 收件人=nil 服务正常运行",
    "mixed": "English/中文 Name（必填） Address地址为空 Company未设置 Login成功 Bank账户 School请选择 OK已收到 Save并退出 Send失败",
    "ocr": "姓|名 收|件|人 公可名称 详細地址 用户各称 开户銀行 门牌昊 手杌号 联系入 所在城巿",
}
NEGATIVE_SUBJECTS = "本页内容 所选文件 操作记录 系统状态 预览图片 缓存信息 通知设置 页面布局 显示效果 帮助文档".split()
NEGATIVE_MESSAGES = "已更新 无需修改 暂不可用 已恢复 正在加载 已保存 同步成功 未发生变化 需要刷新 已重置".split()


def noisy(value, mode, rng):
    if mode == "space":
        return rng.choice([" ", "　", "  "]).join(value) if len(value) <= 8 else " ".join(
            value[i:i + 3] for i in range(0, len(value), 3))
    if mode == "wrap":
        split = rng.randint(len(value) // 3, 2 * len(value) // 3)
        return value[:split] + "\n" + value[split:]
    if mode == "typo":
        pairs = {"司": "同", "市": "巿", "县": "具", "号": "昊", "室": "窒", "1": "l", "0": "O"}
        i = rng.choice([i for i, char in enumerate(value) if char in pairs])
        return value[:i] + pairs[value[i]] + value[i + 1:]
    return value


def generate():
    rng = Random(SEED)
    seen = set()

    def render(scenario, template):
        text, entities, pos = "", [], 0
        for match in re.finditer(r"\{([a-z])(?::(\w+))?\}", template):
            text += template[pos:match.start()]
            slot, mode = match.groups()
            for _ in range(1000):
                if slot == "p":
                    kind, raw = "person", person(rng)
                elif slot in "ocsbhuge":
                    kind, raw = "organization", organization(rng, slot)
                else:
                    kind, raw = "address", address(rng, slot)
                if raw not in seen:
                    break
            else:
                raise ValueError("Entity pool exhausted")
            seen.add(raw)
            value = noisy(raw, mode, rng)
            entities.append(dict(kind=kind, start=len(text), end=len(text) + len(value)))
            text += value
            pos = match.end()
        text += template[pos:]
        return dict(scenario=scenario, text=text.replace("|", "\n"), entities=entities)

    rows = []
    for scenario, templates in TEMPLATES.items():
        for template in templates:
            rows.extend(render(scenario, template) for _ in range(10))
        rows.extend(render(scenario, item) for item in NEGATIVES[scenario].split())
    rows.extend(render("negative", subject + message)
                for subject in NEGATIVE_SUBJECTS for message in NEGATIVE_MESSAGES)
    rng.shuffle(rows)
    for i, row in enumerate(rows, 1):
        row["id"] = f"zh-{i:04d}"
    return rows


def validate(rows):
    assert len(rows) == len({row["id"] for row in rows}) == len({row["text"] for row in rows}) == 1200
    assert Counter(row["scenario"] for row in rows) == {s: 100 for s in [*TEMPLATES, "negative"]}
    assert sum(not row["entities"] for row in rows) == 210
    entities = Counter()
    unique = set()
    for row in rows:
        text = row["text"]
        assert "{" not in text and "}" not in text
        end = 0
        for entity in row["entities"]:
            start, stop = entity["start"], entity["end"]
            assert end <= start < stop <= len(text)
            value = text[start:stop]
            assert value == value.strip() and value not in unique
            unique.add(value)
            entities[entity["kind"]] += 1
            end = stop
    return entities


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=DEFAULT_PATH)
    args = parser.parse_args()
    rows = generate()
    counts = validate(rows)
    payload = "".join(json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n" for row in rows).encode()
    digest = sha256(payload).hexdigest()
    if digest != HOLDOUT_SHA256:
        raise ValueError(f"Holdout changed ({digest}). Check the generator and Python version.")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(f"{len(rows)} samples, {dict(counts)}, sha256={digest}")


if __name__ == "__main__":
    main()
