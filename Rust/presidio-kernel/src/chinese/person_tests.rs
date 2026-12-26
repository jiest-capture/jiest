use super::*;

fn names(text: &str, fragments: &[&str]) -> Vec<String> {
    let predictions = fragments
        .iter()
        .map(|word| {
            let start = text.find(word).unwrap();
            Span {
                start,
                end: start + word.len(),
                kind: Kind::Person,
                score: 0.98,
            }
        })
        .collect();
    recognize(text, predictions, 1)
        .iter()
        .map(|hit| text[hit.start..hit.end].to_string())
        .collect()
}

#[test]
fn multilingual_fields_and_fullwidth_delimiters() {
    let text = "📝审批人［端木之夏］\nuser_name=肖蕾 team=demo\nCard Holder 阿布都•哈力克\nDear 刘昕，早上好";
    assert_eq!(
        names(text, &[]),
        ["端木之夏", "肖蕾", "阿布都•哈力克", "刘昕"]
    );
}

#[test]
fn recover_both_sides_of_fragmented_person_predictions() {
    let text = "尉迟子凡，端木子谦，阿丽娅 · 吾买尔";
    assert_eq!(
        names(text, &["子凡", "端木", "阿丽娅"]),
        ["尉迟子凡", "端木子谦", "阿丽娅 · 吾买尔"]
    );
}

#[test]
fn ocr_label_and_role_allow_mistranscribed_leading_glyph() {
    let text = "姓 各：\n欧 阳 曼 宁\n☀️晨林小越（技术主管）\n代收人 肖峰宇";
    assert_eq!(names(text, &[]), ["欧 阳 曼 宁", "林小越", "肖峰宇"]);
}

#[test]
fn mentions_and_replies_stop_at_message_text() {
    let text = "@扎西仁青 等下见\n有谁认识司徒博文吗？\n19:08 李颖：请联系薛昕\n@买尔哈巴•图尔逊 记得回复谢子寒";
    assert_eq!(
        names(text, &[]),
        [
            "扎西仁青",
            "司徒博文",
            "李颖",
            "薛昕",
            "买尔哈巴•图尔逊",
            "谢子寒"
        ]
    );
}

#[test]
fn form_and_chat_headers_do_not_become_people() {
    let text = "联系人管理\n请选择代收人\n操作人：未设置\n时间：12:58\n姓名格式无效\n单价：25元\n@所有人\n姓名：请重新输入\n公司联系人信息\nfilename=绿色草地";
    assert!(names(text, &["联系人管理", "时间", "单价"]).is_empty());
}

#[test]
fn machine_field_prefix_cannot_be_part_of_another_identifier() {
    assert_eq!(
        names("org_name=宇恒科技\nfoo2name=辰星\nlog name=刘乐天", &[]),
        ["刘乐天"]
    );
}

#[test]
fn ascii_period_separates_independent_names_and_ui_text() {
    let text = "张蕾.李黛，职员：益西卓嘎，姓名：潘寒.用户";
    assert_eq!(
        names(text, &["张蕾", "李黛"]),
        ["张蕾", "李黛", "益西卓嘎", "潘寒"]
    );
}

#[test]
fn display_names_and_cc_fields_do_not_include_the_mailboxes() {
    let text = "To: 李昊 <one@example.org>, \"公冶云岚\" <two@example.org>\nCC：高 嵘；薛静\n密送：吴真和方琪\n参会人：程学林、江蓓";
    assert_eq!(
        names(text, &[]),
        [
            "李昊",
            "公冶云岚",
            "高 嵘",
            "薛静",
            "吴真",
            "方琪",
            "程学林",
            "江蓓"
        ]
    );
}

#[test]
fn professional_titles_bound_the_name() {
    let text = "尊敬的吴沁怡女士，您好。\n部门主管：司 空 云 鹤\n秦静怡 博士\n顾问 章安宁\n技术负责人｜沈泽洋\n肖然（主任）";
    assert_eq!(
        names(text, &[]),
        [
            "吴沁怡",
            "司 空 云 鹤",
            "秦静怡",
            "章安宁",
            "沈泽洋",
            "肖然"
        ]
    );
}

#[test]
fn uncommon_compounds_and_spaced_prediction_fragments() {
    let text = "赫连雨航\n申屠锦\n澹 台 明 悦\n📷 乔 天远\n汤妍 心\n";
    assert_eq!(
        names(text, &["天远", "汤妍"]),
        ["赫连雨航", "申屠锦", "澹 台 明 悦", "乔 天远", "汤妍 心"]
    );
}

#[test]
fn headings_and_places_are_not_standalone_compounds() {
    let text = "东方科技\n南宫市\n南门广场\n西门大街\n收件人：未填写\n项目经理：待确认\nCC: ops@example.org\n副本：公司信息\nAUTO: 周五";
    assert_eq!(names(text, &[]), Vec::<String>::new());
}
