use super::*;

fn orgs(text: &str, predictions: Vec<Span>) -> Vec<&str> {
    recognize(text, predictions, 7)
        .into_iter()
        .filter(|s| s.kind == Kind::Organization)
        .map(|s| &text[s.start..s.end])
        .collect()
}

#[test]
fn abbreviations_require_meaningful_context() {
    let text = "💼海屿科技宣布融资\n鹤鸣传媒推出新品牌\n星火实业\n安川商贸与东城物流";
    assert_eq!(
        orgs(text, vec![]),
        ["海屿科技", "鹤鸣传媒", "星火实业", "安川商贸", "东城物流"]
    );
    for generic in [
        "用户数据发布失败",
        "基础建设",
        "查看物流",
        "行业数据发布",
        "公共数据",
        "请选择学校",
        "公司名称：暂无",
        "工作单位：未填写",
        "附近医院",
        "信息技术",
        "订单物流",
    ] {
        assert!(orgs(generic, vec![]).is_empty(), "{generic}");
    }
}

#[test]
fn english_labels_and_generic_industries_are_not_names() {
    let text = "Bank 嘉越银行\nCompany 瀚江实业\n营业网点 春川物流\n快递公司\n写字楼";
    let model = ["Bank 嘉越银行", "快递公司", "写字楼"]
        .into_iter()
        .map(|s| {
            let start = text.find(s).unwrap();
            Span {
                kind: Kind::Organization,
                start,
                end: start + s.len(),
                score: 0.99,
            }
        })
        .collect();
    assert_eq!(orgs(text, model), ["嘉越银行", "瀚江实业", "春川物流"]);
}

#[test]
fn fields_with_optional_ocr_gap_and_machine_keys() {
    let text="店 铺：海 岚服饰\n寄件网点 晴洲设计\n[app] operator=管理员 org_name=启航网络 id=8\n商户：榆林科技税号：略";
    let start = text.find("晴洲").unwrap();
    let predicted = Span {
        kind: Kind::Person,
        start,
        end: start + "晴洲".len(),
        score: 0.99,
    };
    let hits = recognize(text, vec![predicted], 7);
    assert_eq!(
        hits.iter()
            .filter(|hit| hit.kind == Kind::Organization)
            .map(|hit| &text[hit.start..hit.end])
            .collect::<Vec<_>>(),
        ["海 岚服饰", "晴洲设计", "启航网络", "榆林科技"]
    );
    assert!(!hits
        .iter()
        .any(|s| s.kind == Kind::Person && s.start == start));
}

#[test]
fn only_join_standalone_legal_suffixes() {
    let text = "开票单位：厦门泊云智能\n股份有限公司\n杭州海辰软件有限\n责任公司\n深圳铭悦电子\n公司名称：青川咨询\n浙江大学\n公司地址：浙江省杭州市";
    assert_eq!(
        orgs(text, vec![]),
        [
            "厦门泊云智能\n股份有限公司",
            "杭州海辰软件有限\n责任公司",
            "青川咨询",
            "浙江大学"
        ]
    );
}

#[test]
fn retain_complete_hierarchical_suffix() {
    let text = "任职于青禾银行北山支行\n福州市鼓楼区民政局\n济南明德职业技术学院\n云台街道办事处";
    assert_eq!(
        orgs(text, vec![]),
        [
            "青禾银行北山支行",
            "福州市鼓楼区民政局",
            "济南明德职业技术学院",
            "云台街道办事处"
        ]
    );
}

#[test]
fn bilingual_employment_and_affiliation_fields_end_at_the_value() {
    let text = "📇 Vera works at 夏林智能 as a designer\n任职于麦田设计\n小林是远帆材料的员工\n校友会隶属于远洋教育\nref=AB3 dept=松溪信息 role=staff\n所属团队：智禾工业 岗位：前端";
    assert_eq!(
        orgs(text, vec![]),
        [
            "夏林智能",
            "麦田设计",
            "远帆材料",
            "远洋教育",
            "松溪信息",
            "智禾工业"
        ]
    );
}

#[test]
fn paired_and_mixed_legal_entities_do_not_swallow_links_or_verbs() {
    let text = "禾丰新能源与潇湘药业签署合作协议\n北辰金融、海谷建设、归榆数据\n嘉立工程携手南山大学\n金鼎集团及楚川运输联合发布公告";
    assert_eq!(
        orgs(text, vec![]),
        [
            "禾丰新能源",
            "潇湘药业",
            "北辰金融",
            "海谷建设",
            "归榆数据",
            "嘉立工程",
            "南山大学",
            "金鼎集团",
            "楚川运输"
        ]
    );
}

#[test]
fn recognize_short_store_name_without_actions() {
    let text = "🛍 卖家：海雾服饰官方旗舰店 联系商家\nFilled by 松屿食品\nShoP：青澄家居 查看商品\n商家名称：北方百货\n鹭江电商已发货";
    assert_eq!(
        orgs(text, vec![]),
        ["海雾服饰", "松屿食品", "青澄家居", "北方百货", "鹭江电商"]
    );
}

#[test]
fn complete_model_stem_only_with_supported_industry() {
    let text = "盛夏建筑\n朔风咨询\n用户数据\n项目管理\n团队建设";
    let predictions = [("盛夏", Kind::Person), ("朔风", Kind::Organization)]
        .into_iter()
        .map(|(stem, kind)| {
            let start = text.find(stem).unwrap();
            Span {
                start,
                end: start + stem.len(),
                kind,
                score: 0.99,
            }
        })
        .collect();
    assert_eq!(orgs(text, predictions), ["盛夏建筑", "朔风咨询"]);
}

#[test]
fn organizational_ui_and_bare_industry_do_not_imply_a_company() {
    for text in [
        "团队管理",
        "查看物流信息",
        "义务教育",
        "部门名称：待填写",
        "查看商家信息",
        "行业数据同步",
        "电子商务",
        "用户信息更新",
        "城市建设",
        "配送服务",
        "团队建设与安全教育",
        "基础数据发布成功",
        "Shop: 联系商家",
        "meta_team=刚刚更新",
    ] {
        assert!(orgs(text, vec![]).is_empty(), "{text}");
    }
}
