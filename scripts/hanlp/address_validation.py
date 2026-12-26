#!/usr/bin/env python3
"""Sealed v107 second address set. Synthetic evaluation only.

Administrative names are common geographic prefixes. Street, village,
factory and dwelling details are generated independently. Entity boundaries
use Unicode scalar offsets in the displayed text, including internal noise.
"""
from argparse import ArgumentParser
from hashlib import sha256
from pathlib import Path
from random import Random

if __package__:
    from . import address_holdout as first, holdout
else:
    import address_holdout as first
    import holdout

OUTPUT = Path(__file__).resolve().parents[2] / ".build/hanlp/v107/validation/addresses.jsonl"
SEED = 506387149
SHA256 = "f6c82d93a05597b15a28df9afca67f6387424ab6c27a12a9c745485760ee5c6c"
URBAN = """
辽宁省锦州市太和区 陕西省汉中市汉台区 河南省安阳市文峰区 内蒙古自治区鄂尔多斯市东胜区
广东省中山市石岐街道 云南省丽江市古城区 江苏省泰州市海陵区 北京市通州区 山东省东营市东营区
河北省唐山市路北区 浙江省嘉兴市南湖区 四川省乐山市市中区 吉林省四平市铁西区
福建省宁德市蕉城区 江西省赣州市章贡区 重庆市巴南区 上海市宝山区 天津市东丽区
黑龙江省齐齐哈尔市建华区 安徽省马鞍山市雨山区 河南省漯河市郾城区 广东省惠州市惠阳区
四川省内江市东兴区 湖南省岳阳市岳阳楼区 贵州省六盘水市钟山区 浙江省舟山市定海区
""".split()
COUNTIES = """
山东省泰安市宁阳县 河南省焦作市武陟县 海南省澄迈县 江苏省南通市如东县
四川省眉山市仁寿县 广东省梅州市大埔县 陕西省安康市石泉县 山西省临汾市洪洞县
福建省宁德市霞浦县 安徽省池州市青阳县 湖南省怀化市沅陵县 广西壮族自治区梧州市藤县
云南省文山壮族苗族自治州丘北县 江西省吉安市泰和县 河北省沧州市东光县 湖北省荆州市公安县
""".split()
STREETS = """
菊园 祥云 照湖 石亭 石榴 双莲 丰泰 兴禄 槐安 斜塘 竹园 凌河 松庭 瑞桐 泰然 荔湾
繁星 天水 安裕 岱林 燕归 梅树 秋棠 桂香 楚源 银河 早春 柳溪 文曲 红叶 雨虹 云屏
盐仓 朝霞 云杉 香樟 鱼跃 新塘 兰花 沙湾 麟溪 澄园 芦苇 乐业 谷泉 临川 筠竹 瑞东
""".split()
LOCALITIES = """
皓山 蓝湾 朱雀 月河 蕙芳 流水 燕岭 百花 仙湖 田畔 白露 龙池 迎宾 林海 竹山 钟秀
星洲 江城 北坡 丛林 湖光 凌江 镜山 崇文 云桥 观塘 荣景 芝兰 银泉 竹湾 良田 翠峰
高岭 尧山 梧溪 凌湖 凌峰 曙光 新平 乔木 景和 长泰 泉林 灵山 迦南 朗溪 兰溪 樱桃
""".split()
PARKS = """
嘉辉 普元 科景 华进 青阳 德润 百昌 云帆 谷盈 新腾 金旭 隆川 邦泰 卓然 平宇 远新
奥昌 具创 青晟 东恒 泓联 泰耀 协和 金卓 深蓝 博航 东成 昇达 鹏翔 兆元 科扬 富新
开智 达明 恒信 兴联 博南 欧达 邦盛 盛吉 平海 巨泰 利新 旭东 国丰 恒佳 宏启 广泰
""".split()


def build_address(rng, tag):
    pick, n = rng.choice, rng.randint
    city = pick(URBAN)
    if "省" in city and n(1, 4) == 1:
        city = city.split("省")[1]
    township = pick(COUNTIES) + pick(LOCALITIES) + pick(["乡", "镇"])
    village = pick(STREETS) + pick(["村", "村委会", "村"])
    street = pick(STREETS) + pick("路 西街 大道 北街 南路 东巷 横路 街".split())
    house, wing, level = n(20, 920), n(1, 19), n(1, 8)
    letter = pick("ABCD")
    gate = street + str(house) + "号"
    name = pick(PARKS) + pick("工业园区 工业园 电子产业园 科技园 加工区 创业园 工业集中区".split())
    block = pick(LOCALITIES) + pick("新苑 小区 嘉园 家园 花园 公馆 雅居".split())
    flat = f"{n(2, 18)}0{n(1, 7)}"
    door = f"{wing}{pick(['号楼', '栋', '幢'])}{n(1, 5)}单元{flat}室"
    workshop = pick([f"{wing}号厂房", f"{wing}栋厂房", f"{letter}座厂房", first.numeral(wing) + "幢厂房"])
    dash = pick(["-", "至", "－", "—", "~"])
    upper = house + n(1, 9) * 2
    if tag == "numbered_village":
        numbered = pick(["", pick(STREETS), "第"]) + first.numeral(n(2, 28)) + "村"
        return township + numbered + pick([f"{house}号", f"{level}组{house}号", gate, workshop])
    if tag == "rural_plot":
        return township + village + pick([f"第{wing}组{house}号", f"{wing}队{house}号", name + workshop])
    if tag == "workshop":
        return pick([city + name, city + gate, township + village]) + workshop + pick(["", f"{level}楼", "南侧"])
    if tag == "workshop_prefix":
        return city + gate + pick([f"厂房{letter}座", f"厂房{wing}号楼", f"厂房{letter}{wing}栋",
                                   f"厂房第{wing}栋"]) + f"{level}层"
    if tag == "industrial_park":
        return city + name + pick(["西区", "东区", "一期", "三期"]) + f"{wing}号楼{letter}{flat}室"
    if tag == "industrial_detail":
        return pick([city + gate, township]) + name + pick(
            [workshop + f"{level}楼", f"{letter}区{wing}号仓库", f"{wing}号楼{level}层北侧", f"{letter}栋{level}号车间"])
    if tag == "house_number":
        return city + street + pick([f"{house}号甲", f"{house}号之{level}", f"乙{house}号",
                                     f"{house}号院{wing}号楼", f"{house}弄{wing}号", f"{house}号附{level}号"])
    if tag == "house_range":
        extent = pick([f"{house}{dash}{upper}号", f"{house}号{dash}{upper}号", f"{house}号、{upper}号"])
        return city + street + extent + pick(["", workshop, f"{level}层"])
    if tag == "floor_range":
        return city + gate + pick([workshop, name + f"{wing}幢", block + letter + "座"]) + pick(
            [f"{level}{dash}{level + 1}楼", f"{level}02{dash}{level}08室", f"{level}层至{level + 2}层"])
    if tag == "floor_parens":
        left, right = pick(["（）", "()"])
        details = pick([first.numeral(level) + "层", f"{level}楼西侧", f"{level}{dash}{level + 2}层", f"第{level}楼"])
        return city + gate + pick([workshop, name + f"{wing}号楼", letter + "幢"]) + left + details + right
    if tag == "residential":
        return city + gate + block + door
    if tag == "residential_unit":
        return pick([gate, "", city]) + block + pick(["南区", "西区", "二期"]) + door
    if tag == "break_admin":
        return pick([city + "\n" + gate + block + door, township + "\n" + village + gate])
    if tag == "break_building":
        return city + gate + pick([block + "\n" + door, name + "\n" + workshop, workshop + f"\n（{level}楼）"])
    if tag == "break_number":
        return city + street + str(house)[:-1] + "\n" + str(house)[-1] + "号" + pick([door, workshop])
    if tag == "break_twice":
        return pick([city + "\n" + gate + "\n" + block + door, city + "\n" + gate + name + "\n" + workshop,
                     township + "\n" + village + "\n" + gate])
    address = city + gate + pick([name + workshop, block + door])
    if tag == "ocr_spacing":
        indices = rng.sample(range(1, len(address)), n(2, 5))
        return "".join((pick([" ", "　", "  "]) if i in indices else "") + c for i, c in enumerate(address))
    if tag == "ocr_typos":
        noise = {"市": "巿", "号": "另", "街": "衔", "室": "窒", "幢": "撞", "厂": "广",
                 "1": "I", "0": "O", "区": "医", "路": "各"}
        index = pick([i for i, char in enumerate(address) if char in noise])
        return address[:index] + noise[address[index]] + address[index+1:]
    raise ValueError(tag)


# Each line contains five independently authored prompts delimited by '|'.
PROMPTS = {
    "person": [
        "个人联络信息：@|来宾登记地点 @|同事搬家至@，地址已存。|联系人位置标记 @|档案地址更新通知\n@",
        "来访人登记住址是@。|请把卡片寄给我：@|常驻位置填了@|通讯资料 / 地址 @|签收人住处 @",
        "来电人地址备注\n@|👤 名片地址已更新：@|回访对象地址为@|本人所在地点 @|个人资料的邮递地址写的是@。",
    ],
    "organization": [
        "资产所在地址：@|经营地点替换为@。|单位信息卡\n注册地址 @|企业迁址到@|办公场所已搬到@，请勿跑空",
        "本项目落户@。|营业执照资料\n经营地 @|单位通讯地点为@|招标项目地址：@|办事地点公示 @",
        "承租方使用场地 @|营业地址记录为@|分支机构位置详情\n@|业务办理处设于@。|客户资料 / 所在地 @",
    ],
    "address": [
        "地址信息快照　@|此处的实际地址为@。|已收藏地点：@|常用位置列表\n@|最新门牌信息 @",
        "一键导航到@。|实际服务地址如下 @|定位地址 @（常用）|街景检索结果：@|附近地点 · @",
        "请复制详细位置\n@|坐标对应地址为@|新建地址条目 @|🧭 线路起点 @|位置已保存至收藏夹：@",
    ],
    "ecommerce": [
        "商品寄回地点：@|履约地址已更新至@|店铺所在地址 @|可预约到店：@|配送订单的目的地是@。",
        "提货预约\n门店地址 @|商户公示地址 @|发货地址核对：@|请在@办理换货|售后收件处位于@。",
        "本单指定交货点 @|买家备注：帮我寄往@|收货详情页\n默认收货地 @|交易信息 / 自提位置 @|订单更改地点成功\n@",
    ],
    "courier": [
        "承运通知\n货物将送往@|派件路线终点 @|揽件地址已确认为@。|转运位置：@|快递投放点设在@。",
        "收件地更正为@|请在@安排装卸|退运单上写的是@|已改为就近站点 @|包裹到了@，请查收",
        "到件通知\n自提柜位置 @|司机装货地址：@|预约揽件地 @|收件地 · @|托运单\n指定送达地 @",
    ],
    "chat": [
        "你先到@，到了再联系。|我常用的是这个地址 @|碰面地点我发你\n@|群通知：请到@集合|今天去@行不行？",
        "要寄就寄这儿：@|我刚从@回来|这个位置对吗？@|🚙 直接开到@吧|在@门外打电话",
        "有谁知道@怎么走？|下午约在@碰头|麻烦带我到@|位置分享给大家 @|请截个图，地址是@。",
    ],
    "bank": [
        "留存地址核验\n@|银行函件的收件地为@|开户人登记住址 @|信贷档案内的地址：@|支行所在地点 @",
        "抵押登记地点为@。|电子结算资料\n客户常驻地 @|对账单收取地点改为@|贷款申请页\n居所地址 @|寄送信用卡至@",
        "签约资料上的地址是@。|账户持有者通信地 @|资信核查地点：@|交易回单寄至@，运费已付|业务受理网点位于@。",
    ],
    "form": [
        "请核对登记位置 @|表格第七项\n详细地址信息 @|本次申报地：@|联系人地址栏 @|项目申请书中填报@。",
        "材料自取地址为@|业务登记位置：@|填写的收货地址是@|申请回寄地点 @|场所信息（必填）\n@",
        "地址确认单\n已选位置 @|上门服务登记地为@。|发票送达地址 @|受理登记｜现场地址 @|登记信息摘要：@",
    ],
    "terminal": [
        "INFO entry.site='@'|contact_location: @|route buffer => @|[address] target=@|地址回填值：@",
        "getSite() returned @|stdin 位置字段\n@|dst.line1: @|sync address -> @|checkin place=[@]",
        "导入地址列表：@|reply {address: '@'}|log/收货地点=@|place.name: @ (ok)|geo 地址解析完成 @",
    ],
    "mixed": [
        "Place of delivery @|Address CN / 地点 @|Office site → @|China address: @|地址 / Pick-up at @",
        "Visit us: @|Address copied: @|Deliver to @, thanks|业务地址 Business @|Order origin @",
        "Site location details\n@|Saved place · @|Route to @ / 导航|Residence info @|Return address: @ (CN)",
    ],
    "ocr": [
        "联 系 住 址 @|详细地阯为@|寄 存 位 置 @|新 址： @|现场地扯 @",
        "现 居 地 止 @|营 业 地 奌 @|投递地丨址 @|地址核 对 @|住扯一栏 @",
        "第 二 地 址 @|经 营位 置 @|填 写 位 置 @|提货地奌 @|通讯 地址 栏 @",
    ],
}

DECOYS = {
    "empty_field": (
        "厂址信息 登记门牌 楼宇编号 收件地点 生产地址 自提网点位置 村落名称 详细楼层 车间位置 厂房地址 工业区名称 街巷门牌 存放场所地址 默认办公地点 社区地址",
        ["@：无可用记录", "尚未授权读取@", "@（选填项）", "未能自动填充@", "@\n正在申请变更"]),
    "village_counts": (
        "两 三 四 五 六 七 八 九 十 十一 十二 十三 十四 十五 十六",
        ["@村共办丰收节", "本次走访@个村庄", "乡内@个村完成改造", "村级试点覆盖@个村", "@村联合建设灌溉设施"]),
    "industrial_terms": (
        "工业厂房 高层厂房 产业园区 物流基地 工业仓库 生产线 厂房设备 装配车间 工业基地 园区道路 工业园区 居住小区 仓库厂房 厂区大门 住宅建筑",
        ["@验收清单", "@安全管理培训", "修改@设计标准", "本月@巡查记录", "查看@概念图"]),
    "non_address_range": (
        "5—8 7至10 12-15 21～25 36—41 48至51 58-63 76－79 93至98 111-116 201—208 302至305 405～411 508-512 601至608",
        ["请打开@号文件", "园区会议议程（@页）", "分拣@号货箱", "生产车间第@号设备", "当前打印范围：@号表格"]),
    "floor_count": (
        "2 3 4 5 6 7 8 9 10 11 12 13 14 15 16",
        ["楼体方案（@层版）", "展柜共设计@层", "厂房模型\n已绘制@层", "当前建筑高度为@层", "堆放上限（@层）"]),
    "location_terms": (
        "厂房栋号 居民小区地址 省市县名称 村镇地址 工业厂区 住宅区门牌 车间名称 楼层编号 寄件地 货物地址 街道代码 园区名称 房屋坐落 生产场所 单元编号",
        ["[debug] @未定义", "识别出的@无效", "页面提示\n@不符合规范", "@：N/A", "自动清除@缓存"]),
}


def previous_sets():
    previous = first.previous_sets()
    initial = first.generate(previous)
    if sha256(holdout.encode(initial)).hexdigest() != first.SHA256:
        raise ValueError("Preceding address set checksum mismatch")
    return previous + initial


def generate(previous):
    rng = Random(SEED)
    seen = holdout.spans(previous)
    rows = []
    for scenario, lines in PROMPTS.items():
        contexts = "|".join(lines).split("|") * 6
        rng.shuffle(contexts)
        for subtype in first.POSITIVE:
            for _ in range(5):
                prefix, suffix = contexts.pop().split("@")
                for _ in range(1000):
                    value = build_address(rng, subtype)
                    identifier = holdout.key(value)
                    if identifier not in seen:
                        seen.add(identifier)
                        break
                else:
                    raise ValueError("Unique address pool exhausted")
                span = dict(kind="address", start=len(prefix), end=len(prefix) + len(value))
                rows.append(dict(scenario=scenario, subtype=subtype, text=prefix + value + suffix, entities=[span]))
    for subtype, (items, prompts) in DECOYS.items():
        text_pool = [template.replace("@", item) for item in items.split() for template in prompts]
        rng.shuffle(text_pool)
        for scenario in [*PROMPTS, "negative"]:
            for _ in range(20 if scenario == "negative" else 5):
                rows.append(dict(scenario=scenario, subtype=subtype, text=text_pool.pop(), entities=[]))
    rng.shuffle(rows)
    for index, row in enumerate(rows, 1):
        row["id"] = f"valid-{index:04d}"
    return rows


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=OUTPUT)
    args = parser.parse_args()
    previous = previous_sets()
    rows = generate(previous)
    first.validate(rows, previous)
    payload = holdout.encode(rows)
    digest = sha256(payload).hexdigest()
    if digest != SHA256:
        raise ValueError(f"Unexpected validation checksum {digest}")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(f"{len(rows)} records, {len(holdout.spans(rows))} addresses, sha256={digest}")


if __name__ == "__main__":
    main()
