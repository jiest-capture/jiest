use std::sync::LazyLock;

use presidio_kernel::types::slice_chars;
use presidio_kernel::{AnalyzeRequest, AnalyzerEngine, OcrLineInput};

static ENGINE: LazyLock<AnalyzerEngine> = LazyLock::new(AnalyzerEngine::new);

fn request(text: &str) -> AnalyzeRequest {
    let mut request = AnalyzeRequest::new(text);
    request.entities = Some(vec!["LOCATION_ADDRESS".into()]);
    assert_eq!(request.chinese_ai_mask, 0);
    request
}

fn addresses(text: &str) -> Vec<&str> {
    let mut hits = ENGINE.analyze(&request(text)).unwrap();
    assert!(!ENGINE.hanlp_loaded());
    hits.sort_by_key(|hit| hit.start);
    hits.iter()
        .map(|hit| {
            assert_eq!(hit.entity_type, "LOCATION_ADDRESS");
            slice_chars(text, hit.start, hit.end).unwrap()
        })
        .collect()
}

fn check(prefix: &str, address: &str, suffix: &str) {
    let text = format!("{prefix}{address}{suffix}");
    assert_eq!(addresses(&text), [address], "{text}");
}

#[test]
fn village_group_and_house_number() {
    check(
        "收件地址：",
        "陕西省榆林市定边县芦帆乡青砾村六组19号",
        "，备注：自取",
    );
}

#[test]
fn town_and_village_without_province() {
    check("住址：", "绥中县荻北镇皂荚村3组57号", "");
}

#[test]
fn numbered_workshop_in_industrial_park() {
    check("", "河北省衡水市阜城县霞湾镇绣荷工业园7号厂房", "");
}

#[test]
fn production_base_building_and_floor() {
    check(
        "办公地址：",
        "安徽省池州市贵池区雁溪街道西浦生产基地3号楼B座9层902室",
        "",
    );
}

#[test]
fn parenthesized_park_inside_address() {
    check(
        "厂址：",
        "湖北省鄂州市华容区岚洲路36号（纸鸢工业园）6栋1楼",
        "；联系人：测试员",
    );
}

#[test]
fn room_number_without_unit_suffix() {
    check(
        "📦收货地址：",
        "湖州市南浔区凫影巷２６号１２幢２单元５０１",
        " 电话：000-00000000",
    );
}

#[test]
fn adjacent_phone_field_is_not_part_of_the_address() {
    check(
        "地址：",
        "贵州省安顺市西秀区青螺路32号松针苑5栋1单元706室",
        "电话：00000000000",
    );
}

#[test]
fn separate_addresses_do_not_swallow_intervening_fields() {
    let from = "山西省朔州市朔城区鸢尾街17号";
    let to = "湖北省十堰市茅箭区鹃羽路23号";
    let text = format!("发货地址：{from}\n联系电话：00000000000\n收货地址：{to}");
    assert_eq!(addresses(&text), [from, to]);
}

#[test]
fn wrapped_room_is_projected_into_original_ocr_coordinates() {
    let prefix = "🚚地址：";
    let street = "黑龙江省七台河市茄子河区鹭泉路17号4栋2单元";
    let room = "1207室";
    let lines = [
        format!("{prefix}{street}"),
        format!("{room} 电话：00000000000"),
    ];
    let boxes: Vec<_> = lines
        .iter()
        .enumerate()
        .map(|(index, text)| OcrLineInput {
            text: text.clone(),
            left: 20.0,
            top: 12.0 + 26.0 * index as f64,
            width: text.chars().count() as f64 * 16.0,
            height: 22.0,
            confidence: 1.0,
        })
        .collect();
    let mut hits = ENGINE.analyze_ocr_lines(&boxes, &request("")).unwrap();
    hits.sort_by_key(|hit| hit.line_index);
    assert_eq!(hits.len(), 2, "{hits:?}");
    for (i, expected) in [street, room].iter().enumerate() {
        let hit = &hits[i];
        assert_eq!(hit.entity_type, "LOCATION_ADDRESS");
        assert_eq!(hit.line_index, i);
        assert_eq!(
            slice_chars(&lines[i], hit.line_char_start, hit.line_char_end),
            Some(*expected)
        );
        let units: Vec<_> = lines[i].encode_utf16().collect();
        assert_eq!(
            String::from_utf16(&units[hit.line_utf16_start..hit.line_utf16_end]).unwrap(),
            *expected
        );
    }
}

#[test]
fn region_titles_and_generic_instructions_are_not_delivery_addresses() {
    for text in [
        "海南省儋州市",
        "广西壮族自治区贵港市港北区",
        "绣荷工业园",
        "智能制造生产基地",
        "请选择收货地址，填写省市区、街道、门牌号。",
        "村组信息统计：本年度新增农户 42 户",
        "厂房设备清单：编号 3108，状态正常",
        "会议室预订系统 / 切换楼层",
        "地址栏输入网址后按回车",
        "版本号 12.4.8，构建号 2206",
    ] {
        assert!(addresses(text).is_empty(), "{text}");
    }
}

#[test]
fn explicit_filters_and_explanations_apply_to_structured_addresses() {
    let address = "江西省宜春市丰城市东桥乡柳岸村五组18号";
    let mut req = request(&format!("📮注册地址 {address}"));
    req.return_decision_process = true;
    let result = ENGINE.analyze(&req).unwrap();
    assert_eq!(result.len(), 1);
    assert_eq!(
        slice_chars(&req.text, result[0].start, result[0].end),
        Some(address)
    );
    assert_eq!(
        result[0]
            .analysis_explanation
            .as_ref()
            .unwrap()
            .pattern_name
            .as_deref(),
        Some("cn_detailed_address")
    );
    req.allow_list.push(address.into());
    assert!(ENGINE.analyze(&req).unwrap().is_empty());
    req.allow_list.clear();
    req.entities = Some(vec!["EMAIL_ADDRESS".into()]);
    assert!(ENGINE.analyze(&req).unwrap().is_empty());
}

#[test]
fn ffi_ranges_reference_original_bytes_and_skip_invalid_input() {
    use presidio_kernel::ffi::presidio_detailed_address_ranges;
    use std::ffi::c_void;
    unsafe extern "C" fn record(ptr: *mut c_void, start: usize, end: usize) {
        let output = &mut *ptr.cast::<Vec<(usize, usize)>>();
        output.push((start, end));
    }
    let value = "上海市青浦区芦溪路３６号\n松鹤产业园B栋９０１室";
    let text = format!("📦\0地址：{value}  电话：00000000000");
    let mut spans = Vec::<(usize, usize)>::new();
    let ptr = (&mut spans as *mut Vec<_>).cast();
    unsafe {
        presidio_detailed_address_ranges(std::ptr::null(), 1, ptr, Some(record));
        presidio_detailed_address_ranges([0xff].as_ptr(), 1, ptr, Some(record));
        presidio_detailed_address_ranges(text.as_ptr(), text.len(), ptr, None);
        presidio_detailed_address_ranges(text.as_ptr(), text.len(), ptr, Some(record));
    }
    let start = text.find(value).unwrap();
    assert_eq!(spans, [(start, start + value.len())]);
}
