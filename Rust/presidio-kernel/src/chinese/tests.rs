use super::*;
use Kind::*;

fn values(text: &str, model: Vec<Span>, mask: u8) -> Vec<(Kind, &str)> {
    recognize(text, model, mask)
        .into_iter()
        .map(|m| (m.kind, &text[m.start..m.end]))
        .collect()
}

fn prediction(text: &str, value: &str, kind: Kind, score: f32) -> Span {
    let start = text.find(value).unwrap();
    Span {
        start,
        end: start + value.len(),
        kind,
        score,
    }
}

#[test]
fn compound_and_transliterated_names_with_ocr_gaps() {
    let text =
        "👩‍🔬 收件人：欧 阳 菲 菲  手机：13600000000\n联系人：古丽娜尔·阿依提\n21:31 王琳：明天见";
    assert_eq!(
        values(text, vec![], 7),
        [
            (Person, "欧 阳 菲 菲"),
            (Person, "古丽娜尔·阿依提"),
            (Person, "王琳")
        ]
    );
}

#[test]
fn label_and_model_extend_org() {
    let text =
        "工作单位：舟山青 橙信息科技（集团）有限公司\n开户行：中国建设银行西湖支行\n企业简称：青橙";
    assert_eq!(
        values(
            text,
            vec![prediction(text, "信息科技", Organization, 0.97)],
            7
        ),
        [
            (Organization, "舟山青 橙信息科技（集团）有限公司"),
            (Organization, "中国建设银行西湖支行"),
            (Organization, "青橙")
        ]
    );
}

#[test]
fn independent_switches() {
    let text = "姓名：温悦\n公司：云深智能\n地址：深圳市南山区科技路12号";
    let all = [
        (Person, "温悦"),
        (Organization, "云深智能"),
        (Address, "深圳市南山区科技路12号"),
    ];
    for mask in 0u8..=7 {
        let model = vec![
            prediction(text, "温悦", Person, 0.91),
            prediction(text, "云深智能", Organization, 0.96),
            prediction(text, "南山区", Location, 0.9),
        ];
        let expected = all
            .into_iter()
            .filter(|(k, _)| k.flag() & mask != 0)
            .collect::<Vec<_>>();
        assert_eq!(values(text, model, mask), expected);
    }
}

#[test]
fn address_keeps_all_room_chars() {
    for addr in [
        "广东省深圳市南山区粤海街道科技园南路68号A栋2单元2003室",
        "北京市海淀区中关村大街27号院\n5号楼 3 单元 501室",
        "上海市 徐汇区 肇嘉浜路 289 弄 3 号 1601",
        "成都市武侯区人民南路四段88号天府大厦B座203",
        "江苏省昆山市周庄镇新兴村五组12号",
        "西安雁塔区锦绣花园3-2-1201",
        "乌鲁木齐市天山区和平路3号\n富春小区8幢102室",
        "新北市板橋區文明街26號5樓",
    ] {
        let text = format!("📍详细地址：{addr}\n备注：放门口");
        assert_eq!(values(&text, vec![], 7), [(Address, addr)]);
    }
}

#[test]
fn location_corrects_unknown_start() {
    let text = "我现在的办公室改在星云镇青空路58号A栋3层";
    let model = vec![prediction(text, "星云镇", Location, 0.91)];
    assert_eq!(
        values(text, model, 7),
        [(Address, "星云镇青空路58号A栋3层")]
    );
}

#[test]
fn neither_empty_fields_nor_city_headings_are_addresses() {
    for text in [
        "收货地址：请选择所在地区",
        "北京今天有雨",
        "地址：未填写",
        "姓名：请输入真实姓名",
        "公司名称：请选择",
        "登录失败\n联系方式：未添加",
        "金额：人民币20元\n余额：0元",
        "系统提示：请选择银行",
        "上海市人民政府",
        "新建联系人",
        "正在连接服务器",
        "公司内部通知",
        "查询医院",
        "启动完成\nINFO: ok",
    ] {
        let model = text
            .contains("北京")
            .then(|| prediction(text, "北京", Location, 0.99));
        let hits = values(text, model.into_iter().collect(), 7);
        assert!(
            !hits
                .iter()
                .any(|(k, _)| *k != Organization || text != "上海市人民政府"),
            "{text} {hits:?}"
        );
    }
}

#[test]
fn no_overread_into_previous_ocr_row() {
    let text = "姓名：李萍\n北京市昌平区回龙观西大街9号\n上海市静安区南京西路123号";
    assert_eq!(
        values(text, vec![], 7),
        [
            (Person, "李萍"),
            (Address, "北京市昌平区回龙观西大街9号"),
            (Address, "上海市静安区南京西路123号")
        ]
    );
}

#[test]
fn model_only_filter_duplicates_and_invalid_offsets() {
    let text = "😀周淼和雾岛文创共同发布新产品";
    let p = prediction(text, "周淼", Person, 0.88);
    let o = prediction(text, "雾岛文创", Organization, 0.96);
    let bad = vec![
        prediction(text, "新产品", Person, f32::NAN),
        prediction(text, "发布", Organization, 0.4),
        Span {
            start: 2,
            end: 6,
            ..p.clone()
        },
    ];
    assert!(values(text, bad, 7).is_empty());
    assert_eq!(
        values(text, vec![p.clone(), p, o], 7),
        [(Person, "周淼"), (Organization, "雾岛文创")]
    );
}

#[test]
fn contextual_boundaries_beat_inconsistent_model_labels() {
    let text = "肖林在江舟大学工作。\n北京银行与中国农业银行合作。\n联系人：古丽·阿兰\n公司：海星智能有限公司\n配送地址：深圳市南山区明湖路33号";
    let model = vec![
        prediction(text, "肖林在", Person, 0.99),
        prediction(text, "江舟大学", Organization, 0.99),
        prediction(text, "古丽·阿兰\n公司", Organization, 0.98),
        prediction(text, "海星智能有限公司\n", Organization, 0.99),
    ];
    assert_eq!(
        values(text, model, 7),
        [
            (Person, "肖林"),
            (Organization, "江舟大学"),
            (Organization, "北京银行"),
            (Organization, "中国农业银行"),
            (Person, "古丽·阿兰"),
            (Organization, "海星智能有限公司"),
            (Address, "深圳市南山区明湖路33号")
        ]
    );
}

#[test]
fn label_values_ignore_form_validation_and_actions_even_with_strong_predictions() {
    for (line, hint, kind) in [
        ("收货人：待确认", "待确认", Person),
        ("账户姓名：格式有误", "格式有误", Person),
        ("联系人列表", "列表", Person),
        ("企业：未认证", "未认证", Organization),
        ("单位：请重新选择", "选择", Organization),
    ] {
        let spans = values(line, vec![prediction(line, hint, kind, 0.991)], 3);
        assert!(spans.is_empty(), "{line} {spans:?}");
    }
}

#[test]
fn whitespace_boundaries_and_model_punctuation_preserve_original_offsets() {
    let text = "🪴 向 北澜实业。";
    let view = View::new(text, false);
    assert!(view.gap("🪴向".len()));
    assert!(!view.gap("🪴向北".len()));
    assert!(!view.gap(0));
    assert!(!view.gap(view.text.len()));
    let model = vec![prediction(text, "北澜实业。", Organization, 0.94)];
    assert_eq!(values(text, model, 2), [(Organization, "北澜实业")]);
}

#[test]
fn field_status_requires_a_complete_action_or_state() {
    for action in ["保存", "查询", "更新", "审核", "同步"] {
        for status in ["中", "失败", "完成", "超时"] {
            let text = format!("公司名称：{action}{status}");
            let value = text.split_once('：').unwrap().1;
            assert!(
                values(&text, vec![prediction(&text, value, Organization, 0.98)], 2).is_empty()
            );
        }
    }
    for state in ["请勿更改", "暂时无法访问", "与原有记录相同", "沿用历史设置"]
    {
        assert!(placeholder(state));
    }
    for name in ["同步智造", "匹配科技", "更新咨询", "审核通软件"] {
        assert!(!placeholder(name));
    }
}

#[test]
fn compacted_fields_never_split_a_scalar_or_cross_empty_values() {
    for head in ["负责人", "抄送", "企业名称", "寄送地址", "收件人", "@"] {
        for gap in ["", "＝", " : \n", "\u{3000}", "［", " · ", "｜", "\r\n"] {
            for body in [
                "",
                "🫙",
                "龚 䶮",
                "𠮷野🌱",
                "部 门：产品",
                "🏘️汇安里３栋\n⑪室",
            ] {
                let text = format!("🛠️ {head}{gap}{body}\n\n");
                for found in recognize(&text, vec![], 7) {
                    let value = text.get(found.start..found.end).unwrap();
                    assert!(
                        !value.trim().is_empty() && !value.contains("\n\n"),
                        "{text:?}"
                    );
                    assert!((0.5..=1.0).contains(&found.score));
                }
            }
        }
    }
}

#[test]
fn city_and_district_agency_require_adjacent_model_evidence() {
    for (delimiter, expected) in [
        ("", "海州市云台区档案馆"),
        ("\n", "云台区档案馆"),
        (" ", "云台区档案馆"),
    ] {
        let text = format!("来函：海州市{delimiter}云台区档案馆");
        let spans = vec![
            prediction(&text, "云台区档案馆", Organization, 0.95),
            prediction(&text, "海州市", Location, 0.95),
        ];
        assert_eq!(values(&text, spans, 2), [(Organization, expected)]);
    }
}

#[test]
fn extending_a_name_must_not_remove_a_neighboring_entity() {
    let text = "🧑‍💼芙拉·海力拜访东溪市康养医院";
    let found = values(
        text,
        vec![
            prediction(text, "芙拉", Person, 0.99),
            prediction(text, "东溪市康养医院", Organization, 0.90),
        ],
        3,
    );
    assert!(
        found.contains(&(Organization, "东溪市康养医院")),
        "{found:?}"
    );
    assert!(found.iter().any(|(kind, value)| *kind == Person
        && value.starts_with("芙拉·海力")
        && !value.contains("东溪")));
}
