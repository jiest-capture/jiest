#!/usr/bin/env python3
"""Generate the v107 synthetic, address-only blind evaluation set.

Geographic prefixes are common place names. All street, village, development,
and building combinations are invented. No user text or model output is read.
Each span is [start, end) in Unicode scalars of the visible string, including
OCR substitutions, internal breaks, range separators and parenthesized floors.
"""
from argparse import ArgumentParser
from collections import Counter
from hashlib import sha256
from pathlib import Path
from random import Random

if __package__:
    from . import acceptance, holdout
else:
    import acceptance
    import holdout

SEED = 107921063
SHA256 = "55c66feceb58f1665e138cfb99b8e4c24ba8b7f64f0e0afe01bcd30c3ba0ecba"
OUTPUT = Path(__file__).resolve().parents[2] / ".build/hanlp/v107/addresses.jsonl"
URBAN = """
山东省潍坊市奎文区 湖北省荆州市沙市区 安徽省蚌埠市蚌山区 广东省江门市蓬江区
浙江省金华市婺城区 福建省漳州市龙文区 辽宁省营口市站前区 湖南省株洲市天元区
江苏省镇江市润州区 重庆市北碚区 天津市河北区 北京市丰台区 上海市松江区
陕西省渭南市临渭区 吉林省松原市宁江区 四川省宜宾市翠屏区 山西省运城市盐湖区
贵州省安顺市西秀区 河南省开封市龙亭区 山东省威海市环翠区 广西壮族自治区北海市海城区
云南省保山市隆阳区 江苏省宿迁市宿城区 浙江省台州市椒江区 福建省莆田市城厢区
""".split()
RURAL = """
江苏省徐州市沛县 云南省红河哈尼族彝族自治州石屏县 广西壮族自治区柳州市鹿寨县
河南省信阳市罗山县 安徽省合肥市庐江县 江西省九江市修水县 四川省南充市南部县
山东省济宁市嘉祥县 浙江省衢州市龙游县 湖北省黄冈市英山县 湖南省常德市桃源县
广东省潮州市饶平县 福建省三明市尤溪县 陕西省汉中市洋县 河北省承德市隆化县
""".split()
STEMS = """
博原 书泽 流萤 玉鹭 南岬 渔港 翠榆 长屿 鸿岭 石鹤 海隅 杏林 桐光 钟鸣 穗宁 飞桥
滩头 五岭 飞星 归雁 雾松 鹤桥 菱角 白枫 清塘 澄沙 芳华 湘竹 漫湖 花田 沿江 青樟
惠泽 丹石 安泉 玉滩 西麓 安浦 竹岭 蓝田 新浦 龙舟 红棉 海门 松涧 星渡 竹泉 凝香
观云 宁泽 秀池 鹤林 碧竹 东渡 楠溪 晴洲 清港 若溪 石堰 书香 荷溪 海源 栖松 云漪
""".split()
SITES = """
智凯 远帆 楚安 千成 聚拓 博杉 正南 尚科 佳弘 清越 优能 东诚 汉诺 麦田 致成 锦通
佰和 兴耀 慧源 迈岳 旭辰 泽锐 新跃 优联 鼎和 宏康 兴航 瑞光 畅隆 信鸿 凯德 森云
朗通 启航 凯恒 京信 卓兰 泽润 通源 晋诚 恒立 巨丰 宝顺 林港 沣合 广智 明洲 骏源
""".split()
DIGITS = "零一二三四五六七八九"
POSITIVE = """
numbered_village rural_plot workshop workshop_prefix industrial_park industrial_detail
house_number house_range floor_range floor_parens residential residential_unit
break_admin break_building break_number break_twice ocr_spacing ocr_typos
""".split()


def numeral(n):
    tens, units = divmod(n, 10)
    return (("" if tens == 1 else DIGITS[tens]) + "十" if tens else "") + (DIGITS[units] if units else "")


def street_address(rng, tag):
    choose, n = rng.choice, rng.randint
    stem = lambda: choose(STEMS)
    city = choose(URBAN)
    if "省" in city and n(0, 3) == 0:
        city = city.split("省", 1)[1]
    county = choose(RURAL)
    town = stem() + choose(["镇", "乡"])
    village = stem() + choose(["自然村", "村"])
    road = stem() + choose("街 巷 大道 路 东路 南街 大街 中路 西路".split())
    number, block, floor = n(12, 790), n(1, 16), n(1, 9)
    gate = road + str(number) + "号"
    park = choose(SITES) + choose("工业区 产业园区 工业园 物流园 经济开发区 制造基地 创新产业园".split())
    residence = stem() + choose("名苑 一品 小区 府邸 家园 花园 新居 雅筑".split())
    room = f"{n(2, 29)}0{n(1, 9)}"
    unit = f"{block}{choose(['栋', '幢', '号楼'])}{n(1, 6)}单元{room}室"
    wing = choose("ABCD") + str(block)
    shop = choose([f"第{block}号厂房", f"{block}幢厂房", f"{wing}栋厂房", numeral(block) + "号厂房"])
    sep = choose(["—", "至", "-", "－", "～"])
    higher = number + n(1, 8) * 2
    if tag == "numbered_village":
        village = choose(["", stem(), "第"]) + numeral(n(1, 26)) + "村"
        return county + town + village + choose([f"{n(1, 10)}组{block}号", gate, f"{number}号院", shop])
    if tag == "rural_plot":
        return county + town + village + choose([f"{block}社{number}号", f"{block}组{number}号", park + shop])
    if tag == "workshop":
        return choose([county + town + village, city + gate, city + park]) + shop + choose(["", f"{floor}层", "东侧"])
    if tag == "workshop_prefix":
        return city + gate + choose([f"厂房{wing}区", f"厂房{block}栋", f"厂房{wing}座", f"厂房第{block}幢"]) + f"{floor}楼"
    if tag == "industrial_park":
        return city + park + choose(["南区", "北区", "一期", "二期"]) + f"{wing}栋{room}室"
    if tag == "industrial_detail":
        return choose([city + gate, county + town]) + park + choose(
            [shop + f"{floor}层", f"{block}号仓库{floor}区", f"{wing}栋第{floor}车间", f"{block}幢{floor}楼西侧"])
    if tag == "house_number":
        return city + road + choose([f"甲{number}号", f"{number}号之{block}", f"{number}弄{block}号",
                                     f"{number}号附{block}号", f"{number}号院{block}楼", f"{number}号乙"])
    if tag == "house_range":
        return city + road + choose([f"{number}{sep}{higher}号", f"{number}号{sep}{higher}号",
                                     f"{number}、{higher}号"]) + choose(["", shop, f"{floor}楼"])
    if tag == "floor_range":
        return city + gate + choose([park + f"{wing}座", shop, residence + f"{block}栋"]) + choose(
            [f"{floor}{sep}{floor + 2}层", f"{floor}01{sep}{floor}06室", f"第{floor}至{floor + 1}楼"])
    if tag == "floor_parens":
        left, right = choose([("(", ")"), ("（", "）")])
        detail = choose([f"第{floor}层", numeral(floor) + "楼", f"{floor}层东侧", f"{floor}{sep}{floor + 1}楼"])
        return city + gate + choose([shop, park + f"{wing}栋", f"{block}号楼"]) + left + detail + right
    if tag == "residential":
        return city + gate + residence + unit
    if tag == "residential_unit":
        return choose([gate, city, ""]) + residence + choose(["东区", "北区", "三期"]) + unit
    if tag == "break_admin":
        return choose([city + "\n" + gate + residence + unit, county + "\n" + town + village + gate])
    if tag == "break_building":
        return city + gate + choose([park + "\n" + shop, residence + "\n" + unit, shop + f"\n（第{floor}层）"])
    if tag == "break_number":
        return city + road + str(number)[:1] + "\n" + str(number)[1:] + "号" + choose([shop, unit])
    if tag == "break_twice":
        return choose([city + "\n" + gate + park + "\n" + shop, county + town + "\n" + village + "\n" + gate,
                       city + "\n" + gate + residence + "\n" + unit])
    raw = city + gate + choose([park + shop, residence + unit])
    if tag == "ocr_spacing":
        cuts = rng.sample(range(2, len(raw) - 1), n(2, 5))
        return "".join((choose([" ", "　", "  "]) if i in cuts else "") + c for i, c in enumerate(raw))
    if tag == "ocr_typos":
        pairs = {"区": "凶", "省": "眚", "市": "巿", "号": "昊", "厂": "广", "室": "宝", "1": "l", "0": "O", "楼": "搂", "单": "単"}
        pos = choose([i for i, c in enumerate(raw) if c in pairs])
        return raw[:pos] + pairs[raw[pos]] + raw[pos + 1:]
    raise ValueError(tag)


# Each placeholder denotes the sole sensitive span.
CONTEXTS = {
    "person": [
        "名片上的地址是@。", "常用联络地 @", "来访登记｜居住地@", "个人资料中的通信地点\n@", "家属地址更新为@",
        "访客所在地址 @（已核对）", "通讯录 · 工作地点@", "联系人备注：搬至@", "回访联系地：@。", "已保存住宅 @",
        "来电登记\n客户居住地 @", "住户档案　@", "证件资料所列住所：@", "地址卡片\n@\n设为首选", "📒 私人地址 @",
    ],
    "organization": [
        "执照住所栏载明@", "单位档案\n场所位置 @", "营业地点调整至@，请知悉。", "登记经营场所为@。", "资产清册｜坐落 @",
        "新址公示\n@\n即日起启用", "办公楼所在位置更新至@", "客户网点：@", "交接地址确认函\n@", "经营场地 @（自有）",
        "项目所在地变更为@", "办事处地址如下\n@", "材料送至该单位：@", "档案记载场址为@。", "分部选址 @",
    ],
    "address": [
        "坐落信息：@", "地址册 / 备用 @", "目的地址已修改为@。", "地图收藏点\n@\n已同步", "位置详情 → @",
        "线下服务地点 @", "新增位置标记 @", "从@出发，路线已规划。", "原始地址：@。", "自定义地点　@",
        "定位结果为@", "地址簿第 2 项：@", "所在位置详情\n@", "经核对，地址为@", "🏷 备用地点 @",
    ],
    "ecommerce": [
        "商品详情｜产地地址 @", "请将样品送到@。", "买家修改收货地为@", "退换货中心位置\n@", "库存地点：@（可自提）",
        "送装订单\n预约地点 @", "订单履约地 @", "退款凭证填写地址@", "付款后请到@取货", "售后寄修点 @",
        "所在仓地址已改为@", "货物交付地点：@", "预订信息\n送货至@，请先致电。", "商家资料页·地址 @", "样品存放在@。",
    ],
    "courier": [
        "请把包裹放到@。", "运单打印\n卸货地点 @", "本票投递至@，已签收", "揽收点坐标 @", "快件转运到@",
        "运输终点确认：@", "物流调度\n司机前往@装货", "取货详细地址 @", "包裹寄出地为@。", "改派地 @（已确认）",
        "退件请交到@", "寄递路线\n收件端 @", "原派送位置 @", "请到指定位置收件：@", "配送地点已锁定 @",
    ],
    "chat": [
        "门口碰头吧，地址是@", "你看下这个位置 @", "下午去@看看", "明早直接到这里👇\n@", "我把新场地发群里：@",
        "地址我记得是@，对吧？", "能把东西带到@吗", "去@得多久？", "发票寄这里就行 @", "赶紧过来，定位 @",
        "我现在就在@。", "群里说要去@开会", "给师傅发一下地址\n@", "📍 我到@了", "地图上输入@试试",
    ],
    "bank": [
        "对账函收件地 @", "贷款资料记载房产位于@", "账单邮递信息\n投递地 @", "客户预留住址为@。", "抵押物坐落：@",
        "变更后的账单地址 @", "请核实函证寄往@。", "银行留存场地 @", "资产所在地 @（已核实）", "开户资料\n经营地址 @",
        "签约服务地点为@", "收款账户登记地：@", "邮寄回执\n目的地 @", "账户资料变更\n新登记地址 @", "网点导航：@",
    ],
    "form": [
        "填报地址 * @", "申请表\n实际使用场所 @", "项目选址（必填）@", "请确认已填位置 @", "办事申请｜详细地点：@",
        "登记表第六栏：@", "经营地址（中文）\n@", "承租物所在位置 @", "注册信息填写地 @", "证照表单\n所在地址 @",
        "详细地点填报为@。", "装机地址 @", "申报地点确认：@", "材料取回地点为@", "所在场所地址\n@\n核对无误",
    ],
    "terminal": [
        "DEBUG addr_cn='@'", "geocode target → @", "INFO place: @ | ok", "src_addr=@; stored", "输入参数[位置] = @",
        "event: site_changed\nnew=@","locate: found @", "shipping.place = @", "cache.insert(@)", "地址写入队列：@",
        "WARN 缺失坐标，原值@","site[0] -> @", "result.address_cn: @", "trace dst=@ done", "metadata {place: '@'}",
    ],
    "mixed": [
        "Site address (CN) @", "Please deliver here: @", "Base location｜@", "Returns Dept. 地址 @", "Pickup point @ / China",
        "Reservation @\nCheck in", "Address line: @（已验证）", "Mailing info\nCN @", "New branch 地址：@", "Location pin → @",
        "地址 saved as @", "Receiving site: @", "On-site service at @", "Where / 地点 @", "Invoice address @ [OK]",
    ],
    "ocr": [
        "详 細 位 置 @", "经营揚所 @", "寄 迭 地 址：@", "往 址栏 @", "收货 域址 @", "登記地点 @",
        "营 业 地 止 @", "发 货 点 @", "地址记彔 @", "現用地阯 @", "场 地 地 址 @",
        "资 料｜座落 @", "地址 l @", "位 置 说 明 @", "门 牌 地址 @",
    ],
}

# Hard negatives use location vocabulary, numeric ranges and quantity statements
# without identifying a resident, organization or specific physical destination.
NEGATIVE = {
    "empty_field": (
        "工厂地址 村组门牌 园区地址 楼栋位置 乡镇街道 生产经营地址 住宅门牌号 办公地址 工业用地坐落 仓库门牌 送货详细位置 厂房楼层 户籍地址 单元楼号 地图位置",
        ["@：待补全", "@（暂未提供）", "请重新核实@字段", "系统提示：@为空", "@\n此项已隐藏"]),
    "village_counts": (
        "二 三 四 五 六 七 八 九 十 十一 十二 十三 十四 十五 十六",
        ["@村联动开展清洁活动", "本镇共辖@个行政村", "已完成对@个村的农田普查", "规划覆盖范围（@个村）", "@村联合采购农具"]),
    "industrial_terms": (
        "厂房 园区 产业园 工业区 厂区仓库 厂房屋顶 厂房楼梯 生产车间 仓储用地 仓库通道 物流园区 单层厂房 工厂宿舍 新建厂房 住宅楼",
        ["@维护预算表", "本季度@施工进度", "@管理规定（修订版）", "查看@面积统计", "@\n设计方案尚未确定"]),
    "non_address_range": (
        "2-6 3～5 16—19 20至24 31-33 45－47 56—60 78-82 91至96 101-108 202—205 301至309 401～409 502-506 603至612",
        ["@号机台暂停使用", "请阅读第@页的厂房说明", "抽检范围：@号样品", "园区通勤车（@号线）", "附件：@号工单"]),
    "floor_count": (
        "2 3 4 5 6 7 8 9 10 11 12 15 16 18 20",
        ["建筑限高（@层）", "该设备最多可叠放@层", "厂房设计图\n共@层，结构待审", "请选择层数：@层", "建筑模型（@层版）"]),
    "location_terms": (
        "街道名称 小区名称 门牌范围 厂区楼层 车间编号 行政村编码 工业园名称 楼栋代号 村组地址 住宅单元号 场所地址 乡镇名称 园区编号 道路名称 房间号",
        ["WARN @字段类型错误", "OCR：未检测到@", "表单校验未通过\n@须手动录入", "@ = null", "帮助中心 | @填写示例"]),
}


def previous_sets():
    earlier = acceptance.previous_sets()
    fourth = acceptance.generate(earlier)
    if sha256(holdout.encode(fourth)).hexdigest() != acceptance.SHA256:
        raise ValueError("Acceptance corpus checksum mismatch")
    return earlier + fourth


def generate(previous):
    rng = Random(SEED)
    seen = holdout.spans(previous)
    rows = []
    for scenario, contexts in CONTEXTS.items():
        prompts = contexts * 6
        rng.shuffle(prompts)
        for subtype in POSITIVE:
            for _ in range(5):
                before, after = prompts.pop().split("@")
                for _ in range(1000):
                    address = street_address(rng, subtype)
                    canonical = holdout.key(address)
                    if canonical not in seen:
                        seen.add(canonical)
                        break
                else:
                    raise ValueError("Address pool exhausted")
                text = before + address + after
                span = dict(kind="address", start=len(before), end=len(before) + len(address))
                rows.append(dict(scenario=scenario, subtype=subtype, text=text, entities=[span]))
    for subtype, (choices, templates) in NEGATIVE.items():
        texts = [template.replace("@", value) for template in templates for value in choices.split()]
        rng.shuffle(texts)
        for scenario in [*CONTEXTS, "negative"]:
            for _ in range(20 if scenario == "negative" else 5):
                rows.append(dict(scenario=scenario, subtype=subtype, text=texts.pop(), entities=[]))
    rng.shuffle(rows)
    for i, row in enumerate(rows, 1):
        row["id"] = f"addr-{i:04d}"
    return rows


def validate(rows, previous):
    keys = {holdout.key(r["text"]) for r in rows}
    assert len(rows) == len(keys) == len({r["id"] for r in rows}) == 1440
    assert keys.isdisjoint(holdout.key(r["text"]) for r in previous)
    assert {holdout.template_key(r) for r in rows}.isdisjoint(holdout.template_key(r) for r in previous)
    assert len({holdout.template_key(r) for r in rows if r["entities"]}) == 165
    addresses = holdout.spans(rows)
    assert len(addresses) == 990 and addresses.isdisjoint(holdout.spans(previous))
    for scenario in [*CONTEXTS, "negative"]:
        group = [r for r in rows if r["scenario"] == scenario]
        assert len(group) == 120
        counts = Counter(r["subtype"] for r in group if r["entities"])
        assert counts == ({} if scenario == "negative" else {s: 5 for s in POSITIVE})
        assert Counter(r["subtype"] for r in group if not r["entities"]) == {
            s: (20 if scenario == "negative" else 5) for s in NEGATIVE}
    for row in rows:
        text = row["text"]
        assert len(text) <= 76 and len(text.splitlines()) <= 4
        assert len(row["entities"]) <= 1
        for span in row["entities"]:
            start, end = span["start"], span["end"]
            assert span["kind"] == "address" and 0 <= start < end <= len(text)
            assert text[start:end].strip() == text[start:end]


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=OUTPUT)
    args = parser.parse_args()
    previous = previous_sets()
    rows = generate(previous)
    validate(rows, previous)
    payload = holdout.encode(rows)
    digest = sha256(payload).hexdigest()
    if digest != SHA256:
        raise ValueError(f"Unexpected v107 digest {digest}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(f"{len(rows)} records, {len(holdout.spans(rows))} addresses, sha256={digest}")


if __name__ == "__main__":
    main()
