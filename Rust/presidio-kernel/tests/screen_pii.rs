use std::sync::LazyLock;

use presidio_kernel::recognizers::financial::{validate_iban, validate_luhn};
use presidio_kernel::recognizers::global_pii::{validate_cn_resident_id, validate_sg_nric_fin};
use presidio_kernel::types::slice_chars;
use presidio_kernel::{AnalyzeRequest, AnalyzerEngine};

static ENGINE: LazyLock<AnalyzerEngine> = LazyLock::new(AnalyzerEngine::new);

fn detected<'a>(entity: &str, text: &'a str) -> Vec<&'a str> {
    let mut request = AnalyzeRequest::new(text);
    request.entities = Some(vec![entity.to_owned()]);
    let mut results = ENGINE.analyze(&request).unwrap();
    results.sort_by_key(|r| r.start);
    results
        .iter()
        .map(|r| {
            assert_eq!(r.entity_type, entity);
            slice_chars(text, r.start, r.end).unwrap()
        })
        .collect()
}

#[test]
fn resident_id_requires_both_calendar_date_and_checksum() {
    let text = "证件１１０１０５２００００２２９００２１持有人；身分證110105 20240229 002x有效";
    assert_eq!(
        detected("CN_RESIDENT_ID", text),
        [
            "１１０１０５２００００２２９００２１",
            "110105 20240229 002x"
        ]
    );
    // The first three have a matching check digit but an impossible date.
    for invalid in [
        "110105190002290025",
        "110105202302290022",
        "110105202404310020",
        "110105202402290021",
    ] {
        assert!(!validate_cn_resident_id(invalid));
        assert!(detected("CN_RESIDENT_ID", invalid).is_empty());
    }
    assert!(detected("CN_RESIDENT_ID", "A110105200002290021 1101052000022900214").is_empty());
}

#[test]
fn international_identifiers_respect_boundaries_and_context() {
    assert!(validate_sg_nric_fin("M1234567K"));
    assert!(!validate_sg_nric_fin("M1234567X"));
    assert_eq!(
        detected("SG_NRIC_FIN", "证件S1234567D与M1234567K有效"),
        ["S1234567D", "M1234567K"]
    );
    assert_eq!(
        detected("PASSPORT_NUMBER", "護照號碼：Ｅ１２３４５６７８签发地"),
        ["Ｅ１２３４５６７８"]
    );
    assert_eq!(detected("US_SSN", "SSN: 123456780"), ["123456780"]);
    assert!(detected("US_SSN", "Order 123456780 123-45-6789 666-11-1222").is_empty());
    assert!(detected("UK_NHS", "NHS: 000 000 0000").is_empty());
}

#[test]
fn birthday_recognizer_rejects_impossible_dates() {
    assert_eq!(
        detected(
            "DATE_OF_BIRTH",
            "我的生日：2000年2月29日出生；DOB: 29/02/2024"
        ),
        ["2000年2月29日", "29/02/2024"]
    );
    for invalid in [
        "生日：1900年2月29日",
        "出生日期：2021年4月31日",
        "DOB: 2023-02-29",
        "Birthday 2020/01-03",
        "Build: 2024-02-29",
    ] {
        assert!(detected("DATE_OF_BIRTH", invalid).is_empty());
    }
}

#[test]
fn addresses_are_independently_switchable() {
    let text = "收货地址：北京市朝阳区示范路18号3楼\nShip to 17 Sample Street";
    assert_eq!(
        detected("LOCATION_ADDRESS", text),
        ["北京市朝阳区示范路18号3楼"]
    );
    assert_eq!(
        detected("INTERNATIONAL_ADDRESS", text),
        ["17 Sample Street"]
    );
    assert!(detected("INTERNATIONAL_ADDRESS", "Progress 123\nSample Street").is_empty());
}

#[test]
fn payment_card_issuer_length_and_checksum_must_agree() {
    for card in [
        "4000000000006",
        "2221000000000009",
        "6200 0000 0000 0000 05",
        "4000-0000-0000-0000-006",
        "3782 822463 10005",
    ] {
        assert!(validate_luhn(card));
        assert_eq!(detected("CREDIT_CARD", &format!("卡号{card}有效")), [card]);
    }
    assert_eq!(
        detected("CREDIT_CARD", "卡號４１１１　１１１１　１１１１　１１１１"),
        ["４１１１　１１１１　１１１１　１１１１"]
    );
    assert!(detected(
        "CREDIT_CARD",
        "4111-1111-1111-1112 2220000000000000 7700000000000008 0000000000000000"
    )
    .is_empty());
}

#[test]
fn security_code_stays_in_labeled_field() {
    assert_eq!(
        detected(
            "CARD_SECURITY_CODE",
            "卡片安全碼：０４２；CVC2: 123；CID: 1234"
        ),
        ["０４２", "123", "1234"]
    );
    for text in [
        "CVV 2031",
        "CVV 100%",
        "CVV: 163.5",
        "CVV: 163-456",
        "CVV2163",
        "CVC\n999",
        "CVV 163px",
        "CVV: $163",
    ] {
        assert!(detected("CARD_SECURITY_CODE", text).is_empty());
    }
}

#[test]
fn iban_stops_at_the_country_specific_length() {
    for iban in [
        "NO83 0000 0000 001",
        "NO83　0000　0000　001",
        "DE09000000000000000001",
        "lv69 test 0000 0000 0000 1",
        "MK07-0000-0000-0000-001",
    ] {
        assert!(validate_iban(iban));
        assert_eq!(
            detected("IBAN_CODE", &format!("账号{iban} BIC: TESTDEFF")),
            [iban]
        );
    }
    for invalid in [
        "ZZ39000000000000001",
        "DE0900000000000000001",
        "DE00 3704 0044 0532 0130 00",
        "NO83000000000012",
    ] {
        assert!(!validate_iban(invalid));
        assert!(detected("IBAN_CODE", invalid).is_empty());
    }
}

#[test]
fn bank_labels_exclude_unrelated_ui_text() {
    assert_eq!(detected("SWIFT_BIC", "SWIFT/BIC：TESTDEFF"), ["TESTDEFF"]);
    assert!(detected("SWIFT_BIC", "Swift compiler\nBANK TRANSFER").is_empty());
    assert!(detected("ABA_ROUTING_NUMBER", "Routing: 000000000").is_empty());
    assert_eq!(
        detected("ABA_ROUTING_NUMBER", "Routing: 021000021"),
        ["021000021"]
    );
}
