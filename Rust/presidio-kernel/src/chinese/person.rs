use super::organization::ORG_SUFFIX;
use super::*;

static CONTEXT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?:(?<field>姓[名各]|性名|联系[人入]|联络人|聯絡人|收件[人者]|收[货貨]人|寄件人|发件人|代收人|签收人|",
        r"收款人|付款人|持卡人|开户人|户名|客户经理|经办人|负责人|患者|申请人|操作[人员]|审核人|审批人|",
        r"授权人|委托人|受托人|登记人|报销人|配送员|快递员|收方|寄方|户主|来电人|当事人|职员|员工|",
        r"(?i-u:full_?name|user_?name|name|recipient|receiver|contact|account_?holder|card_?holder|",
        r"payee|sender|employee|applicant|operator|owner|customer|actor|user))",
        r"(?:姓名|名字|名称)?|",
        r"[@＠]|我叫|我是|回复|回覆|转告|转给|打给|发给|发送给|通知|联系|认识|找一下|请找|邀请|",
        r"(?:尊敬的|亲爱的|您好|你好|麻烦|感谢|谢谢|请问|(?i-u:hello|hi|dear|thanks))[,，]?|",
        r"(?i-u:(?:approved|signed|issued|created|sent|verified|submitted)by))",
        r#"["'”]?[:：=＝为是]?["'“「【\[［(（]?\n?"#
    )).unwrap()
});

static NAME: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\p{Han}{1,12}(?:[·•・‧⋅∙．.]\p{Han}{1,12}){0,3}").unwrap());

static SPEAKER: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?:^|[\n「【>]|[0-9]{1,2}[:：][0-9]{2})",
        r"(\p{Han}{2,8}(?:[·•・‧⋅∙]\p{Han}{1,10})?)",
        r"(?:[:：】」]|[0-9]{1,2}[:：][0-9]{2})"
    ))
    .unwrap()
});

static RECIPIENTS: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?:收件[人者]|收信人|寄送给|发件人|密件抄送|抄送|密送|暗送|抄报|副本|聯絡人|联系人|",
        r"参会人(?:员)?|参与人(?:员)?|出席人(?:员)?|与会者|参会名单|(?i-u:to|bcc|cc|recipients?|attendees?))",
        r"(?:人|给|列表|名单)?[:：=＝]?\n?"
    )).unwrap()
});

static ROLE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"先生|女士|小姐|老[师師]|教[师師]|同[学學]|博士|教授|律师|工程师|设计师|医生|医师|护士|师傅|师兄|师姐|",
        r"主任|主管|总监|经理|组长|班长|专员|店长|顾问|助理|同事|负责人|经办人|联系人|收件人|发件人",
    )).unwrap()
});

static END: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"说|回复|记得|麻烦|请|通知|你好|您好|查收|确认|办理|帮忙|",
        r"今天|明天|昨天|晚上|下午|上午|已经|收到|提交|签收|负责|来自|申请|转账|",
        r"吗$|么$|吧$|呢$|呀$|啊$|了$|的|在|是|有空|一起"
    ))
    .unwrap()
});

static HEADING: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:请|查看|正在|系统|服务|姓名|登记|更新|项目|订单|物流|快递|账户|账号|付款|支付|",
        r"确认|转账|消息|聊天|发送|所有|全部|大家|管理员|客服|会员|明天|今天|昨天)|",
        r"(?:方式|号码|信息|日期|状态|编号|单号|时间|金额|姓名|经理|老师|先生|女士|同学|",
        r"联系人|负责人|操作人|收件人|发件人|持卡人|收款人|付款人|寄件人|电话|通知|管理|",
        r"广场|大街|公园|地铁|大厦|入口|出口|小区|大道|园区|中心|科技|实业|控股|数据|有限|网络|股份|集团)$"
    ))
    .unwrap()
});

fn compound(name: &str) -> bool {
    static COMPOUND: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r"^(?:司[马馬]|上官|慕容|[诸諸]葛|南[宫宮]|皇甫|宇文|尉[迟遲]|夏侯|欧阳|歐陽|[东東]方|",
            r"西[门門]|令狐|司徒|[独獨]孤|司空|公[孙孫]|长孙|長孫|端木|公羊|[闻聞]人|[鲜鮮]于|",
            r"[万萬]俟|[单單]于|太史|仲[孙孫]|赫[连連]|[轩軒][辕轅]|澹台|公冶|淳于|[闾閭]丘|",
            r"太叔|申屠|公[输輸]|公西|公良|宗政|百里|呼延|[夹夾]谷|漆雕|拓跋|段干|南[门門]|",
            r"左丘|[乐樂]正|壤[驷駟]|濮[阳陽]|[钟鍾][离離]|[东東]郭|[东東]野|[归歸]海|",
            r"羊舌|微生|子[车車]|[单單]父|[东東][门門]|公伯|公仲|公叔)"
        ))
        .unwrap()
    });
    COMPOUND.is_match(name)
}

fn surname(s: &str) -> bool {
    const FAMILY: &str = concat!(
        "赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏水窦章云苏潘葛奚范彭郎鲁韦昌马苗凤花",
        "方俞任袁柳鲍史唐费廉岑薛雷贺倪汤滕殷罗毕郝安常乐于时傅皮卞齐康伍余元卜顾孟平黄穆萧尹姚邵汪毛禹狄米贝明计成戴宋",
        "茅庞熊纪舒屈项董梁杜阮蓝闵席季麻强贾路娄危江童颜郭梅盛林刁钟徐邱骆高夏蔡田樊胡凌霍虞万支柯管卢莫经房解应宗丁邓",
        "郁单杭洪包诸左石崔龚程邢滑裴陆荣翁荀羊惠甄曲封储靳井段富巫乌焦巴牧山谷车侯秋仲宫宁仇栾甘武刘景詹叶司黎白蒲卓谭",
        "翟蔺辛晏温庄柴阎连冉边姬申聂敖简曾关岳帅欧向肖赖龙贲缪覃涂阚阙蒙乔付祝易祁闫南沙牟耿艾饶趙孫吳鄭馮陳韓楊許呂張",
        "嚴謝鄒蘇馬賀羅齊顧黃蕭鄧劉葉溫莊譚關歐龍喬盧"
    );
    s.starts_with(|c: char| FAMILY.contains(c)) || compound(s)
}

fn transliterated(name: &str) -> bool {
    name.contains(DOTS)
        || [
            "扎西",
            "次仁",
            "索朗",
            "白玛",
            "卓玛",
            "丹增",
            "巴桑",
            "阿依",
            "古丽",
            "阿布",
            "买买提",
        ]
        .iter()
        .any(|part| name.contains(part))
}

const DOTS: [char; 8] = ['·', '•', '・', '‧', '⋅', '∙', '．', '.'];

pub(super) fn plausible_name(name: &str, labeled: bool) -> bool {
    if placeholder(name)
        || HEADING.is_match(name)
        || ROLE.is_match(name)
        || ORG_SUFFIX.is_match(name)
        || NAME.find(name).is_none_or(|m| m.end() != name.len())
    {
        return false;
    }
    let n = name.chars().count();
    (2..=4).contains(&n)
        || ((3..=24).contains(&n) && transliterated(name))
        || (labeled && (5..=8).contains(&n) && !surname(name))
}

fn contextual_name(name: &str) -> bool {
    plausible_name(name, false)
        && (transliterated(name) || compound(name) || (name.chars().count() <= 3 && surname(name)))
}

fn candidate(view: &View, start: usize) -> Option<&str> {
    let value = field(prefix(&view.text[start..], 32));
    let mut name = NAME.find(value)?.as_str();
    if let Some((left, right)) = name.split_once(['.', '．']) {
        if placeholder(right) || (surname(left) && surname(right)) {
            name = left;
        }
    }
    let min = prefix(name, if compound(name) { 3 } else { 2 }).len();
    if let Some(title) = ROLE.find(&name[min..]) {
        name = &name[..min + title.start()];
    }
    if let Some(tail) = END.find(&name[min..]) {
        name = &name[..min + tail.start()];
    }
    if let Some((left, right)) = name.split_once(['和', '与', '及']) {
        if left.len() >= min && contextual_name(left) && surname(right) {
            name = left;
        }
    }
    // A single space can split a chat handle from its body. Keep word-internal
    // spaces in OCR runs such as a spaced compound surname or middle dot.
    if name.chars().count() > if compound(name) { 4 } else { 3 } {
        for (i, ch) in name.char_indices().skip(2) {
            if i >= min
                && is_han(ch)
                && view.gap(start + i)
                && name[..i].ends_with(is_han)
                && !name[i..].contains(DOTS)
                && name[i..].chars().nth(1).is_some()
                && !view.gap(start + i + ch.len_utf8())
                && contextual_name(&name[..i])
            {
                return Some(&name[..i]);
            }
        }
    }
    Some(name)
}

fn valid_label(view: &View, label: regex::Match<'_>) -> bool {
    !label
        .as_str()
        .starts_with(|c: char| c.is_ascii_alphabetic())
        || view.gap(label.start())
        || !view.text[..label.start()].ends_with(|c: char| c.is_ascii_alphanumeric() || c == '_')
}

fn recipients(view: &View, out: &mut Vec<Span>) {
    for label in RECIPIENTS.find_iter(&view.text) {
        if !valid_label(view, label)
            || !(label.as_str().ends_with([':', '：', '=', '＝', '\n']) || view.gap(label.end()))
        {
            continue;
        }
        // Parse display names only. Mailboxes belong to the email recognizer.
        let line = prefix(&view.text[label.end()..], 512)
            .split(['\n', ':', '：', '。', '！', '？'])
            .next()
            .unwrap_or_default();
        let mut start = label.end();
        for entry in line.split_inclusive([',', '，', ';', '；', '、', '|', '/']) {
            let name = entry.trim_start_matches(['"', '\'', '“', '【', '「', '@']);
            let mut i = start + entry.len() - name.len();
            start += entry.len();
            while i < start {
                let Some(value) = candidate(view, i) else {
                    break;
                };
                if !contextual_name(value) || i + value.len() > start {
                    break;
                }
                out.push(view.span(i, i + value.len(), Kind::Person, 0.92));
                i += value.len();
                if view.text[i..].starts_with(['和', '与', '及']) {
                    i += '和'.len_utf8();
                } else if !view.gap(i) {
                    break;
                }
            }
        }
    }
}

fn roles(view: &View, out: &mut Vec<Span>) {
    static BRACKET: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"[（(【\[［]\p{Han}{0,6}$").unwrap());
    for title in ROLE.find_iter(&view.text) {
        let tail = &view.text[title.end()..];
        let start = title.end() + tail.len()
            - tail
                .trim_start_matches(['：', ':', '=', '｜', '|', '·', '、', '\n'])
                .len();
        if (start > title.end() || view.gap(start))
            && !tail.starts_with(['）', ')', '】', ']', '］'])
        {
            if let Some(name) = candidate(view, start).filter(|n| contextual_name(n)) {
                out.push(view.span(start, start + name.len(), Kind::Person, 0.9));
            }
        }
        let before = &view.text[..title.start()];
        let offset = before.char_indices().rev().nth(6).map_or(0, |(i, _)| i);
        let bracket = BRACKET.find(&before[offset..]);
        let end = bracket.map_or_else(
            || before.trim_end_matches(['|', '｜', '·', '-', '/']).len(),
            |m| offset + m.start(),
        );
        let mut best = None;
        for (i, ch) in before[..end].char_indices().rev().take(4) {
            if !is_han(ch) {
                break;
            }
            // Vision can prepend an avatar glyph to names with a parenthesized role.
            if (bracket.is_some() || view.gap(i) || !before[..i].ends_with(is_han))
                && contextual_name(&before[i..end])
            {
                best = Some(i);
            }
        }
        if let Some(i) = best {
            out.push(view.span(i, end, Kind::Person, 0.91));
        }
    }
}

pub(super) fn people(view: &View, model: &[Span], out: &mut Vec<Span>) {
    for c in CONTEXT.captures_iter(&view.text) {
        let Some(label) = c.get(0) else { continue };
        if !valid_label(view, label) {
            continue;
        }
        let Some(name) = candidate(view, label.end()) else {
            continue;
        };
        let field = c.name("field").is_some()
            && (label.as_str().contains([
                ':', '：', '=', '＝', '【', '[', '［', '「', '(', '（', '为', '是',
            ]) || view.gap(label.end()));
        if (field && plausible_name(name, true)) || contextual_name(name) {
            let score = if field { 0.95 } else { 0.87 };
            out.push(view.span(label.end(), label.end() + name.len(), Kind::Person, score));
        }
    }
    for c in SPEAKER.captures_iter(&view.text) {
        let Some(m) = c.get(1) else { continue };
        let name = m.as_str().trim_end_matches('说');
        if contextual_name(name) {
            out.push(view.span(m.start(), m.start() + name.len(), Kind::Person, 0.83));
        }
    }
    recipients(view, out);
    roles(view, out);
    let mut base = 0;
    for row in view.text.split_inclusive('\n') {
        let name = row.trim_end_matches('\n');
        if name.len() <= 16
            && (3..=4).contains(&name.chars().count())
            && compound(name)
            && contextual_name(name)
            && !name.ends_with(['区', '路', '街', '镇', '站', '县', '村', '市'])
        {
            out.push(view.span(base, base + name.len(), Kind::Person, 0.81));
        }
        base += row.len();
    }
    for p in model.iter().filter(|s| s.kind == Kind::Person) {
        let start = view.index(p.start);
        let end = view.index(p.end);
        let left = view.text[..start]
            .char_indices()
            .rev()
            .nth(1)
            .map_or(start, |(i, _)| i);
        if compound(&view.text[left..start]) && plausible_name(&view.text[left..end], false) {
            out.push(view.span(left, end, Kind::Person, p.score));
        } else if let Some((i, _)) =
            view.text[..start]
                .char_indices()
                .next_back()
                .filter(|&(i, _)| {
                    view.gap(start)
                        && (view.gap(i) || !view.text[..i].ends_with(is_han))
                        && contextual_name(&view.text[i..end])
                })
        {
            out.push(view.span(i, end, Kind::Person, p.score));
        } else if let Some(name) = candidate(view, start) {
            if start + name.len() <= end {
                continue;
            }
            // Stop expansion at the next independent entity before validating the name.
            let limit = view.source[start + name.len() - 1] + 1;
            let name = model
                .iter()
                .filter(|other| {
                    other.kind == Kind::Organization && other.start >= p.end && other.start < limit
                })
                .map(|other| other.start)
                .min()
                .map_or(name, |i| &view.text[start..view.index(i)]);
            if start + name.len() > end
                && (compound(name) || transliterated(name) || view.gap(end))
                && contextual_name(name)
            {
                out.push(view.span(start, start + name.len(), Kind::Person, p.score));
            }
        }
    }
}

#[cfg(test)]
#[path = "person_tests.rs"]
mod tests;
