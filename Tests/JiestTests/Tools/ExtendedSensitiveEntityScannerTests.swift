import XCTest
@testable import Jiest

final class ExtendedSensitiveEntityScannerTests: XCTestCase {

    // MARK: - Defaults & Grouping Guarantees

    func testDefaultEnabledKindsContainCoreAndChatKinds() {
        let expected: Set<SensitiveEntityKind> = [
            .email, .phone, .ipv4, .ipv6, .apiKey, .jwt,
            .creditCard, .cardSecurityCode, .idCard, .address, .privateKey, .birthday, .face,
            .chatNicknames, .chatAvatars, .chatMentions
        ]
        XCTAssertEqual(AutoRedactionConfig.defaultEnabledKinds, expected)
        XCTAssertEqual(AutoRedactionConfig().enabledKinds, expected)
        XCTAssertEqual(SensitiveEntityKind.ruleKinds.count, 32)
        let aiKinds: Set<SensitiveEntityKind> = [.chinesePerson, .chineseOrganization, .chineseAddress]
        XCTAssertEqual(Set(SensitiveEntityGroup.chineseAI.kinds), aiKinds)
        XCTAssertTrue(aiKinds.isDisjoint(with: SensitiveEntityKind.ruleKinds))
        XCTAssertEqual(Set(SensitiveEntityKind.ruleKinds).union(aiKinds), Set(SensitiveEntityKind.allCases))

        let optInKinds = Set(SensitiveEntityKind.allCases).subtracting(expected)
        XCTAssertEqual(optInKinds.subtracting(aiKinds).count, 16)
        for kind in optInKinds {
            XCTAssertFalse(kind.isEnabledByDefault, "\(kind.rawValue) must default OFF")
            XCTAssertNotEqual(kind.group, .core, "\(kind.rawValue) must not be in .core group")
        }
    }

    func testAllGroupsPartitionAllKindsWithoutDuplicates() {
        let grouped = SensitiveEntityGroup.allCases.flatMap(\.kinds)
        XCTAssertEqual(grouped.count, SensitiveEntityKind.allCases.count)
        XCTAssertEqual(Set(grouped), Set(SensitiveEntityKind.allCases))
    }

    func testVillageNamesEndingInChineseNumeralsAndGroupNumbers() {
        for address in ["石桥三村九组", "红叶十村第二组", "柳榆二村十一组", "一村二组"] {
            let text = "住址：\(address)；状态：已保存"
            XCTAssertEqual(SensitiveEntityScanner.addressRanges(in: text).map { String(text[$0]) }, [address])
        }
    }

    func testAddressRuleCompletesIndustrialAndWrappedSuffixesWithoutAI() {
        let addresses = [
            "安徽省芜湖市鸠江区澄江路58号明湾工业园Ｃ２号厂房（四层）",
            "浙江省嘉兴市秀洲区万润路29号云竹产业园厂房编号A-05（3层）",
            "江苏省南通市崇川区青荷路38号\n春景苑7幢2单\n元1405室",
            "福建省泉州市丰泽区珊瑚街12号\r\n静澜公寓五栋\r\n一单元612室"
        ]
        for address in addresses {
            let text = "📦 收件地址：\(address)\n联系人：邹夏"
            let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.address])
            XCTAssertEqual(hits.map(\.match), [address])
            let (masked, count) = SensitiveEntityScanner.maskAddresses(in: text)
            XCTAssertEqual(count, 1)
            XCTAssertEqual(masked, "📦 收件地址：[REDACTED_ADDRESS]\n联系人：邹夏")
        }
    }

    func testIndependentAddressesAndFormFieldBoundaries() {
        let first = "上海市长宁区青云街十八号"
        let second = "天津市南开区清风路5号"
        let text = "\(first)\n\(second)\n订单号：1637842"
        XCTAssertEqual(SensitiveEntityScanner.addressRanges(in: text).map { String(text[$0]) }, [first, second])
        for input in [
            "", "   \n", "地址：", "请选择省市区后填写街道", "第十六单元测试 第8组操作",
            "工号 1 组号 2", "街道办事处 综合科项目组", "请确认订单号和批次号"
        ] {
            XCTAssertTrue(SensitiveEntityScanner.addressRanges(in: input).isEmpty, input)
        }
    }

    // MARK: - sk-xxxx Key Detection

    func testSkPrefixedKeyMatchesGeneralKeysAndExcludesOpenSSH() {
        let text = """
        short=sk-abcd
        medium=sk-1234567890
        openai=sk-proj-AbCdEf1234567890_xyz
        anthropic=sk-ant-api03-AbCdEf1234567890
        ssh=sk-ssh-ed25519@openssh.com
        ecdsa=sk-ecdsa-sha2-nistp256@openssh.com
        """
        let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.apiKey])
        let matched = hits.map(\.match)

        XCTAssertTrue(matched.contains("sk-abcd"))
        XCTAssertTrue(matched.contains("sk-1234567890"))
        XCTAssertTrue(matched.contains("sk-proj-AbCdEf1234567890_xyz"))
        XCTAssertTrue(matched.contains("sk-ant-api03-AbCdEf1234567890"))
        XCTAssertFalse(matched.contains(where: { $0.hasPrefix("sk-ssh-") }))
        XCTAssertFalse(matched.contains(where: { $0.hasPrefix("sk-ecdsa-") }))
    }

    func testOCRRedactionGatewayRedactsShortSkKeyAndPreservesOpenSSH() {
        let input = "Key sk-test1234 and algo sk-ssh-ed25519@openssh.com"
        let result = OCRRedactionGateway.sanitizeForIndex(rawText: input, policy: .redactHighRisk)
        XCTAssertGreaterThanOrEqual(result.redactedCount, 1)
        XCTAssertTrue(result.displayText.contains("[REDACTED_KEY]"))
        XCTAssertFalse(result.displayText.contains("sk-test1234"))
        XCTAssertTrue(result.displayText.contains("sk-ssh-ed25519@openssh.com"))
    }

    // MARK: - Opt-In Categories Respect Disabled-By-Default

    func testOptInCategoriesDoNotTriggerUnderDefaultConfig() {
        let sample = """
        IBAN DE89 3704 0044 0532 0130 00
        ETH 0x71C7656EC7ab88b098defB751B7401B5f6d8976F
        Balance: $12,450.00
        Cookie: session_id=abc123def456ghi789
        /Users/alice/Documents/secret.pdf
        WeChat: alice_dev_2026
        """
        let defaultHits = SensitiveEntityScanner.matchTextEntities(
            in: sample,
            enabledKinds: AutoRedactionConfig.defaultEnabledKinds
        )
        let optInKinds = Set(SensitiveEntityKind.allCases).subtracting(AutoRedactionConfig.defaultEnabledKinds)
        for hit in defaultHits {
            XCTAssertFalse(optInKinds.contains(hit.kind), "Opt-in kind \(hit.kind) should not match by default")
        }
    }

    // MARK: - Dev & Web Opt-In Categories

    func testDevWebOptInCategoriesMatchWhenEnabled() {
        let otpHits = SensitiveEntityScanner.matchTextEntities(
            in: "验证码：849201，5分钟内有效",
            enabledKinds: [.authCodesAndLicenses]
        )
        XCTAssertTrue(otpHits.contains(where: { $0.kind == .authCodesAndLicenses }))

        let signedLink = ["https", "://", "bucket.s3.amazonaws.com", "/file.pdf?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Signature=deadbeef123456"].joined()
        let urlHits = SensitiveEntityScanner.matchTextEntities(
            in: signedLink,
            enabledKinds: [.signedAndShareLinks]
        )
        XCTAssertTrue(urlHits.contains(where: { $0.kind == .signedAndShareLinks }))

        let headerHits = SensitiveEntityScanner.matchTextEntities(
            in: "Cookie: JSESSIONID=9F8E7D6C5B4A3210; csrf_token=xyz987654321",
            enabledKinds: [.httpSessionHeaders]
        )
        XCTAssertTrue(headerHits.contains(where: { $0.kind == .httpSessionHeaders }))

        let cloudHits = SensitiveEntityScanner.matchTextEntities(
            in: "npm_AbCdEfGhIjKlMnOpQrStUvWxYz1234567890",
            enabledKinds: [.cloudAndDevSecrets]
        )
        XCTAssertTrue(cloudHits.contains(where: { $0.kind == .cloudAndDevSecrets }))

        let pathHits = SensitiveEntityScanner.matchTextEntities(
            in: "Opening /Users/alice/Projects/secret-repo/config.yaml",
            enabledKinds: [.localPathsAndIntranet]
        )
        XCTAssertTrue(pathHits.contains(where: { $0.kind == .localPathsAndIntranet }))
    }

    // MARK: - Finance & Crypto Opt-In Categories

    func testFinanceAndCryptoCategoriesMatchWhenEnabled() {
        let seed = "abandon ability able about above absent absorb abstract absurd abuse access accident"
        let cryptoText = """
        Seed: \(seed)
        ETH: 0x71C7656EC7ab88b098defB751B7401B5f6d8976F
        BTC: bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4
        """
        let cryptoHits = SensitiveEntityScanner.matchTextEntities(
            in: cryptoText,
            enabledKinds: [.cryptoSecretsAndWallets]
        )
        XCTAssertTrue(cryptoHits.contains(where: { $0.match.contains("abandon ability") }))
        XCTAssertTrue(cryptoHits.contains(where: { $0.match == "0x71C7656EC7ab88b098defB751B7401B5f6d8976F" }))
        XCTAssertTrue(cryptoHits.contains(where: { $0.match == "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4" }))

        let bankText = "IBAN DE89 3704 0044 0532 0130 00, Routing: 021000021, CVV: 842, EXP: 09/28"
        let bankHits = SensitiveEntityScanner.matchTextEntities(
            in: bankText,
            enabledKinds: [.bankAndCardDetails]
        )
        XCTAssertTrue(bankHits.contains(where: { $0.match.contains("DE89") }))
        XCTAssertTrue(bankHits.contains(where: { $0.match.contains("021000021") }))
        XCTAssertTrue(bankHits.contains(where: { $0.match.contains("842") }))
        XCTAssertTrue(bankHits.contains(where: { $0.match.contains("09/28") }))

        // Invalid IBAN checksum should be rejected
        let badIbanHits = SensitiveEntityScanner.matchTextEntities(
            in: "IBAN DE00 3704 0044 0532 0130 00",
            enabledKinds: [.bankAndCardDetails]
        )
        XCTAssertTrue(badIbanHits.isEmpty)

        let moneyHits = SensitiveEntityScanner.matchTextEntities(
            in: "Total $12,345.67 and 余额 88,000元",
            enabledKinds: [.moneyFigures]
        )
        XCTAssertTrue(moneyHits.contains(where: { $0.match.contains("$12,345.67") }))
        XCTAssertTrue(moneyHits.contains(where: { $0.match.contains("88,000元") }))
    }

    // MARK: - Global PII, Travel, Vehicles, Social, Medical/HR

    func testGlobalAndLifeCategoriesMatchWhenEnabled() {
        let phoneHits = SensitiveEntityScanner.matchTextEntities(
            in: "Call +1 (415) 555-2671 or +81 90-1234-5678",
            enabledKinds: [.globalPhoneAndAddress]
        )
        XCTAssertTrue(phoneHits.contains(where: { $0.kind == .globalPhoneAndAddress }))

        let passportHits = SensitiveEntityScanner.matchTextEntities(
            in: "护照号：E12345678",
            enabledKinds: [.passportAndGlobalIDs]
        )
        XCTAssertTrue(passportHits.contains(where: { $0.kind == .passportAndGlobalIDs }))

        let travelHits = SensitiveEntityScanner.matchTextEntities(
            in: "顺丰单号：SF1234567890123",
            enabledKinds: [.travelAndOrders]
        )
        XCTAssertTrue(travelHits.contains(where: { $0.kind == .travelAndOrders }))

        let vehicleHits = SensitiveEntityScanner.matchTextEntities(
            in: "车牌号：京A88888，坐标 39.9042, 116.4074",
            enabledKinds: [.locationAndVehicles]
        )
        XCTAssertTrue(vehicleHits.contains(where: { $0.kind == .locationAndVehicles }))

        let socialHits = SensitiveEntityScanner.matchTextEntities(
            in: "微信号：jiest_support_01",
            enabledKinds: [.socialAndAccountIDs]
        )
        XCTAssertTrue(socialHits.contains(where: { $0.kind == .socialAndAccountIDs }))

        let hrHits = SensitiveEntityScanner.matchTextEntities(
            in: "工号：EMP-20260412 病历号：MR998877",
            enabledKinds: [.medicalAndHRRecords]
        )
        XCTAssertTrue(hrHits.contains(where: { $0.kind == .medicalAndHRRecords }))
    }
}
