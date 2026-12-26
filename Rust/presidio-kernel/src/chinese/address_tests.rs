use super::*;

fn extract(text: &str) -> Vec<&str> {
    let mut hits = Vec::new();
    addresses(&View::new(text, false), &[], &mut hits);
    hits.iter().map(|s| &text[s.start..s.end]).collect()
}

#[test]
fn continue_after_street_number_across_building_types() {
    for value in [
        "重庆市渝中区嘉陵路12号\n银舟新村8幢三单\n元602室",
        "江苏省无锡市滨湖区鸿桥路甲21号晨曦广场Ｃ座7层9０\n６室",
        "青岛市崂山区长江路63号\n云海写字楼A座十七\n层1702室",
        "北京市西城区南大街甲8号紫荆公寓二号楼三单元4O6室",
        "南京市鼓楼区大学路３６号\n望月苑４＃楼一单元 １３２ 室",
        "杭州市西湖区文苑街九十号、碧溪家园⑥栋",
        "上海市，浦东新区，银杏街道，玉兰路80号，天海花园5号楼三单元301",
        "福州市鼓楼区迎宾路３０号，锦华小区Ａ座８楼Ｂ－３０１",
        "广东省/广州市/海珠区/榕树路8号海韵住宅区C座１２层",
    ] {
        let text = format!("🧑🏽‍💼📦送货地点：{value}\n电话：13600000000");
        assert_eq!(extract(&text), [value], "{text}");
    }
}

#[test]
fn ocr_variants_preserve_original_offsets() {
    for value in [
        "四川省成都 市锦江区玉 竹街８号 安居新村 ２撞 ３ 单兀\n４０８室",
        "南昌市东湖区青年路１O５号 乐园公寓\n３幢２单\u{200B}元五〇三室",
        "浙江省绍兴市越城区中山街１０号海星小区三栋２单元5０8窒",
    ] {
        let text = format!("Billing Address： {value} 备注：已发出");
        assert_eq!(extract(&text), [value], "{text}");
    }
}

#[test]
fn stop_at_fields_and_distinct_rows() {
    let address = "北京市西城区文昌街19号\n迎春公寓3栋2单元901室";
    for tail in [
        "\n2026年元旦",
        "2024",
        "，备注：请勿放在东门",
        "\n个人中心",
        "\n金额：666元",
    ] {
        let text = format!("寄往{address}{tail}");
        assert_eq!(extract(&text), [address], "{text}");
    }
    let address = "重庆市渝北区人民路42号";
    for tail in [
        "，快递已送到",
        "\n个人中心",
        "\n2025年8月寄出",
        "\n2025-10-03",
        "\n2026.02.10 12:00",
        "\nINFO: delivered",
        "\n12:34",
        "\n联系电话：12800000000",
    ] {
        let text = format!("寄往{address}{tail}");
        assert_eq!(extract(&text), [address], "{text}");
    }
    let other = "上海市静安区安静路10号";
    assert_eq!(extract(&format!("{address}\n{other}")), [address, other]);
}

#[test]
fn reject_non_location_ui_and_ocr_noise() {
    for text in [
        "请先设置收货地址",
        "地址：请选择您的地区",
        "上海市人民政府",
        "个人中心\n金额：18元",
        "找回账号，管理中心",
        "切换工作区",
        "运行日志：1撞，3单兀，7窒",
        "北京市西城区人民政府",
    ] {
        assert!(extract(text).is_empty(), "{text}");
    }
}

#[test]
fn extend_street_numbers_through_annexes_and_back_lots() {
    for address in [
        "成都市金牛区香樟路七十二号附5号",
        "武汉市武昌区绣岭街23附二号3栋一单元501",
        "台北市大安區安和路23號之三",
        "南京市江宁区天光街前18号",
        "天津市河西区新城道18号后3号院",
        "昆明市五华区学林路108号附6号\n栖云雅筑5号楼3单元702室",
    ] {
        let text = format!("地址：{address}  联系电话：13800000000");
        assert_eq!(extract(&text), [address], "{text}");
    }
}

#[test]
fn infer_unknown_residential_names_from_two_structural_units() {
    for address in [
        "杭州市余杭区溪云里弄南边二幢三单元603室",
        "福建省泉州市丰泽区琴台水榭8栋4单元801室",
        "上海市杨浦区晓光路17号\n紫荆书院1期9号楼5层507室",
        "成都市青羊区同心街42号北岸云庭三号院一幢802室",
        "星河叠翠5幢2单元\n1506室",
        "夜雨堂Ｂ座７层７０８",
        "汀兰晴川三号楼２０２",
        "三生万物壹号院东侧7单元1301室",
        "云幕天阶9栋1001室",
    ] {
        assert_eq!(extract(address), [address], "{address}");
    }
}

#[test]
fn unknown_name_needs_strong_evidence_and_stays_on_one_row() {
    let address = "厦门市湖里区清风街１０号";
    for tail in [
        "\n步骤三\n请选择5号楼3单元",
        "\n物流单号20250011228860",
        "\n温馨提示1号楼2单元",
        "\n订单编号3号楼702室",
        "\n售后电话13800000000",
        "\n后2025年更新",
        "\n交付记录7楼2024年",
        "\n后13800000000",
    ] {
        let text = format!("{address}{tail}");
        assert_eq!(extract(&text), [address], "{text}");
    }
    for text in [
        "匿名平台3号",
        "课程表8楼2025年",
        "前台记录7楼13988888888",
        "客服提醒1号楼3单元",
    ] {
        assert!(extract(text).is_empty(), "{text}");
    }
    let other = "风荷清韵7栋3单元";
    let text = format!("{address}\n已更新\n{other}");
    assert_eq!(extract(&text), [address, other]);
}

fn precise(text: &str) -> Vec<&str> {
    let mut hits = Vec::new();
    detailed_addresses(&View::new(text, false), &mut hits);
    hits.iter().map(|s| &text[s.start..s.end]).collect()
}

#[test]
fn rural_and_industrial_details_are_available_without_ner() {
    for address in [
        "吉安市峡江县罗田镇东岭村第十四村民小组六十一号",
        "襄阳市南漳县石门镇第六村三片区十五组十七号",
        "泗阳镇南村二组\n一百零五号",
        "宣城市泾县石桥镇八村海棠物流园北区C－06号仓库（二层）",
        "河北省保定市涞水县大里镇松北村\n物流产业园第2幢西侧",
        "湖南省衡阳市衡南县春城镇勘测产业基地A-6号厂房﹙地上四层﹚",
        "山西省晋城市阳城县丰里镇数科工业园区第十五号厂房（2至4层）",
        "石家庄市新华区石岗街道智谷开发区3＃标准厂房（负一层至三层）",
        "天津市河北区紫荆路街道双塔村现代物流园2号车间（3F）",
        "成都市青白江区桂花园路街道农机生产基地厂房编号：M‑13（一楼、二楼）",
        "温州市瓯海区创客工业园B区4号厂房[二层东侧]",
    ] {
        let text = format!("🚛 经营场所：{address}\n法人：乔然");
        assert_eq!(precise(&text), [address], "{text}");
        assert_eq!(extract(&text), [address], "{text}");
    }
}

#[test]
fn numbered_workshop_floor_and_final_park_lot_form_one_address() {
    for address in [
        "广西桂林市临桂区兰田村新能源产业园B－13号厂房（三至四层）山茶加工基地\n560-9号",
        "镇江市丹徒区新材料基地8幢厂房（1、3、5层）\n云帆智造工业园二区18—21号",
        "遂宁市安居区向阳镇三村轻工园区C4号厂房【第5楼】新北物流园\n108号-110号",
        "厦门市同安区智造园区二期13号厂房(2-3层)远洋研发基地\n紫云路445-8号",
        "九江市濂溪区新港镇繁星工业区第九号厂房（三层）\n南溪实验基地19-21",
    ] {
        let text = format!("厂址：{address} 经营范围：金属加工");
        assert_eq!(precise(&text), [address], "{text}");
    }
}

#[test]
fn precise_mode_ignores_regions_and_preserves_following_fields() {
    for text in [
        "四川省绵阳市涪城区",
        "所在地：四川省绵阳市涪城区",
        "黄河工业园区",
        "提示：高新区新建产业基地",
        "厂房（装修中）",
        "长沙市轨道交通2号线",
        "地区：东区、南区",
        "开发区管理委员会",
        "编号：2026-03-23",
        "查询第3组数据",
    ] {
        assert!(precise(text).is_empty(), "{text}");
    }
    let address = "云南省普洱市思茅区翠竹物流园A-３号厂房（一层）";
    for tail in [
        "（业务咨询请致电）",
        "\n客户服务中心",
        "\n云岭制造基地\n产品说明",
        "\n龙首工业园区\n2025-05-01",
        "\n所属行业：家具制造",
        "\n法定代表人：黎明",
        " 订单号：48291084",
        "\n联系电话：15600000000",
    ] {
        let text = format!("{address}{tail}");
        assert_eq!(precise(&text), [address], "{text}");
    }
}

#[test]
fn industrial_ocr_and_loading_bays_require_a_site() {
    for address in [
        "阜阳市颍州区柳溪智造基地B5幢广房（3F）",
        "临汾市尧都区清河工业园第六号广房",
        "东港市前阳镇华星物流园2号库",
        "邢台市信都区西岭物流园\n16号卸货口",
        "湖州市吴兴区凤鸣产业园D栋401～404室",
        "洛阳市西工区荷塘街55号乙",
    ] {
        let text = format!("📌 地点 {address}，备注：前台");
        assert_eq!(precise(&text), [address], "{text}");
        assert_eq!(extract(&text), [address], "{text}");
    }
    for invalid in [
        "配货方案：9号库",
        "说明：第四号广房",
        "本周排班：A3号卸货口",
    ] {
        assert!(precise(invalid).is_empty(), "{invalid}");
    }
    let address = "荆门市东宝区向云街98号";
    for prefix in ["地址信息 ", "Location update ", "📦 取件点 → "] {
        let text = format!("{prefix}{address} 乙方签字");
        assert_eq!(precise(&text), [address], "{text}");
    }
}

#[test]
fn ocr_whitespace_inside_a_region_is_not_a_field_boundary() {
    for address in [
        "吉林 省四平 市铁东区南河工业园第八号厂房",
        "龙岩 市新罗区荣光路70号新村八组12号",
        "石家 庄市裕华区华兴路69号1幢一层",
    ] {
        let text = format!("地址：{address}");
        assert_eq!(precise(&text), [address], "{text}");
        assert_eq!(extract(&text), [address], "{text}");
    }
}
