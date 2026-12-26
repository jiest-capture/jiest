use super::{prefix, Kind, LazyLock, Regex, Span, View};

// Common province and city names are anchors. Other administrative divisions
// can start at a label, word boundary or a HanLP location.
static AREA: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"北京|上海|天津|重庆|重慶|香港|澳门|澳門|台湾|臺灣|河北|山西|辽宁|吉林|黑龙江|江苏|浙江|安徽|福建|江西|山东|河南|湖北|湖南|广东|海南|四川|贵州|云南|陕西|甘肃|青海|内蒙古|广西|西藏|宁夏|新疆|",
        r"石家庄|太原|沈阳|长春|哈尔滨|南京|杭州|合肥|福州|南昌|济南|郑州|武汉|长沙|广州|海口|成都|贵阳|昆明|西安|兰州|西宁|呼和浩特|南宁|拉萨|银川|乌鲁木齐|",
        r"深圳|东莞|佛山|珠海|中山|惠州|汕头|大连|苏州|无锡|南通|徐州|常州|青岛|烟台|宁波|温州|嘉兴|绍兴|厦门|泉州|台北|臺北|高雄"
    )).unwrap()
});

static LABEL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r#"(?:地[址阯扯]|住址|厂址|住所地?|注册地[址阯扯]?|经营场所|居所|所在地|居住地|地点|场地|"#,
        r#"(?:寄|发|送|运|搬|迁|改|转寄|配送)[到往至]|(?:住|放|存放)在|居住于|位于|坐落于|"#,
        r#"(?i-u:\b(?:(?:billing|shipping)?addr(?:ess)?|location|(?:ship|deliver|send|mail)to)))"#,
        r#"["”]?[:：=为是]?["“]?\n?"#
    ))
    .unwrap()
});

static BOUNDARY: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"^|[\n:：=,，;；。!！?？|｜→【】“”"'\[\](（]"#).unwrap());

const SITE_SUFFIX: &str = concat!(
    r"(?:(?:工业|产业|科技|创业|科创|软件|智造|创新|制造|产业集聚|产业集群|物流(?:产业)?|工業|產業)(?:园区|園區|园|園|集中区|区)|",
    r"(?:经济技术|高新技术产业|经济|技术|高新)?开发区|加工区|园区|園區|厂区|廠區|物流基地|基地)"
);

static SITE: LazyLock<Regex> = LazyLock::new(|| Regex::new(&format!("^{SITE_SUFFIX}")).unwrap());
static NEXT_SITE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(r"^[\p{{Han}}A-Za-z0-9·-]{{0,18}}?{SITE_SUFFIX}")).unwrap()
});

static PART: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(concat!(
        r"^[\p{{Han}}0-9A-Za-z·]{{1,18}}?",
        r"(?:(?<site>{})|",
        r"(?<admin>特别行政区|特別行政區|自治区|自治區|自治州|自治县|新区|新區|城区|城區|地区|[路街道村城里]?街道(?:办事处)?|村民委员会|村委会|自然村|行政村|片区|省|市|区|區|县|縣|旗|盟|镇|鎮|乡|鄉|村|屯)|",
        r"(?<estate>小区|小區|花园|花園|家园|家園|公寓|公馆|公館|大厦|大廈|新村|广场|廣場|中心|社区|社區|山庄|写字楼|寫字樓|住宅楼|办公楼|宿舍|住宅区|别墅|苑|城)|",
        r"(?<road>大道|大街|胡同|公路|路|街|巷|道|弄|里))"
    ), SITE_SUFFIX)).unwrap()
});

static ADMIN_TAIL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(?:[路街道]?街道(?:办事处)?|市|县|縣|镇|鎮|乡|鄉|村|屯)").unwrap()
});

static SECTION: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:第?[0-9一二两三四五六七八九十百千零〇]{1,5}(?:村民小组|自然村|行政村|生产队|小组|片区|片|村|屯|组|社|队|地块)|",
        r"[东西南北中](?:片区|片|区)|第?[0-9A-Z一二三四五六七八九十]{1,3}(?:期|区|區))"
    )).unwrap()
});

const FACTORY: &str =
    r"(?:(?:标准化?|[甲乙丙丁]类)?(?:厂房|廠房)|车间|車間|仓库|倉庫|生产楼|研发楼|综合楼|物流仓)";
const BUILDING_ID: &str = concat!(
    r"第?(?:[A-Za-z甲乙丙丁]{0,3}[0-9一二两三四五六七八九十百〇零]{1,5}[A-Za-z]?|[A-Z甲乙丙丁]{1,2})",
    r"(?:-[0-9A-Za-z一二三四五六七八九十]{1,4}){0,2}"
);
static FACTORY_ID: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"^(?:{BUILDING_ID}(?:[号號#]?[楼樓栋棟幢座区]|号|號|#)?{FACTORY}|{FACTORY}(?:编号:?)?[#-]?{BUILDING_ID}(?:[号號#]?[楼樓栋棟幢座区]|号|號|#|层|層|室)?)"
    )).unwrap()
});
static FACTORY_KIND: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(&format!("^{FACTORY}")).unwrap());
// Short warehouse and loading-bay names need a numbered industrial site.
static SITE_UNIT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"^{BUILDING_ID}(?:[号號#栋幢座]|号楼)(?:装卸口|卸货口|装货口|库房|库|广房)"
    ))
    .unwrap()
});
static FLOOR: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:(?:(?:地下|地上|负|第|B)?[0-9一二两三四五六七八九十百〇零]{1,3}[楼层樓層Ff]?[-,~至到/]){0,4}",
        r"(?:地下|地上|负|第|B)?[0-9一二两三四五六七八九十百〇零]{1,3}[楼层樓層Ff]|首层|底层|夹层|顶层|首楼|[Ff][0-9]{1,2})",
        r"(?:[东西南北](?:侧|面|区|半层))?"
    )).unwrap()
});

static UNIT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:第?[0-9A-Za-z一二两三四五六七八九十百千零〇甲乙丙丁]{1,7}(?:[-#][0-9A-Za-z]{1,6}){0,2}",
        r"(?:[号號#][楼樓院门铺栋棟幢]|号|號|栋|棟|幢|座|单元|單元|室|房|楼|樓|层|層|铺|门|弄|段|巷|组|期|区|區|梯|#)|[0-9]{1,3}[Ff]|[东南西北正]门)"
    )).unwrap()
});

static LOT_RANGE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:[A-Za-z甲乙丙丁]?[0-9]{1,5}(?:-[A-Za-z0-9]{1,4})?[号號]?[-,~至到及和/]){1,4}",
        r"[A-Za-z甲乙丙丁]?[0-9]{1,5}(?:-[A-Za-z0-9]{1,4})?(?:[号號](?:院|楼|樓)?|室)"
    ))
    .unwrap()
});

// OCR substitutions are accepted only after a geographic component or an explicit label.
static OCR_UNIT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[0-9IlO一二三四五六七八九十〇零]{1,5}(?:单兀|单无|単元|撞|憧|冻|搂|窒|宣|呺)")
        .unwrap()
});

static ROOM: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[-#]?(?:[A-Za-z]-?)?[0-9]{1,5}(?:-[A-Za-z0-9]{1,5}){0,2}[A-Za-z]?").unwrap()
});

static DATE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^(?:19|20)[0-9]{2}[-/.][0-9]{1,2}[-/.][0-9]{1,2}").unwrap());

static ANNEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:[0-9一二三四五六七八九十百零〇]{1,5})?(?:附号?|副号?|之|前|后|後)",
        r"[甲乙丙丁A-Za-z]?[0-9一二三四五六七八九十百零〇]{1,4}(?:号院|号楼|号|號)?"
    ))
    .unwrap()
});

// The name needs a building identifier followed by a separate unit or room.
static RESIDENCE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^([\p{Han}·]{2,12}?)第?(?:[A-Za-z]?[0-9一二两三四五六七八九十百零〇]{1,4}[A-Za-z]?|[A-Za-z])",
        r"(?:[号號#][楼樓院栋棟幢]|栋|棟|幢|座|楼|樓|期|区|區|单元|單元|#|号|號)"
    )).unwrap()
});

static BREAK: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"地址|住址|电话|手机|联系|收货人|收件人|寄件人|签收人|发件人|邮编|姓名|",
        r"公司名称|订单|快递|备注|请|谢谢|麻烦|金额|时间|邮箱|邮政编码|收款人|配送|物流|货物|",
        r"提示|提醒|通知|注意|客服|点击|查看|编号|单号|验证码|运费|发票|付款|签收|日期|状态|",
        r"公司|医院|大学|学院|学校|银行|支行|分行|人民政府|委员会|人民法院|[安政管监育务]局|",
        r"经营范围|法人|法定代表|统一社会|注册资本|营业期限|所属行业|成立日期|产品|业务|简介|描述|说明|",
        r"[^\p{Han}0-9A-Za-z·#,/()~\-]"
    ))
    .unwrap()
});

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Anchor {
    Gap,
    Boundary,
    Area,
    Location,
    Label,
}

// Keep the original end byte for each folded byte, including full-width OCR digits.
fn compact(candidate: &str) -> (String, Vec<usize>, Vec<usize>) {
    let mut text = String::with_capacity(candidate.len());
    let mut ends = Vec::with_capacity(candidate.len());
    let mut lines = Vec::new();
    for (i, c) in candidate.char_indices() {
        let folded = match c {
            '\n' => {
                if lines.len() == 4 {
                    break;
                }
                lines.push(text.len());
                continue;
            }
            '\u{200b}' | '\u{feff}' => continue,
            '－' | '—' | '–' | '‐' | '‑' | '‒' | '﹣' | '−' => '-',
            '，' | '、' => ',',
            '﹙' | '〔' | '【' | '［' | '[' => '(',
            '﹚' | '〕' | '】' | '］' | ']' => ')',
            '〜' => '~',
            '①'..='⑳' => {
                let number = c as u32 - '①' as u32 + 1;
                text.push_str(&number.to_string());
                ends.resize(text.len(), i + c.len_utf8());
                continue;
            }
            '！'..='～' => char::from_u32(c as u32 - 0xfee0).unwrap(),
            _ => c,
        };
        text.push(folded);
        ends.extend(std::iter::repeat_n(i + c.len_utf8(), folded.len_utf8()));
    }
    (text, ends, lines)
}

fn bare_room(text: &str) -> Option<usize> {
    let m = ROOM.find(text)?;
    let suffix = &text[m.end()..];
    if DATE.is_match(text)
        || suffix.starts_with(|c: char| c.is_ascii_alphanumeric() || "-:年月日元件".contains(c))
    {
        return None;
    }
    Some(m.end())
}

fn residence_name(text: &str) -> Option<usize> {
    let parts = RESIDENCE.captures(text)?;
    let name = parts.get(1)?.as_str();
    if name.contains(['省', '市', '县', '縣', '路', '街'])
        || super::placeholder(name)
        || BREAK.is_match(name)
    {
        return None;
    }
    let tail = &text[parts.get(0)?.end()..];
    let second = UNIT.find(tail).is_some_and(|m| {
        m.as_str().ends_with([
            '栋', '棟', '幢', '座', '楼', '樓', '元', '层', '層', '室', '房', '梯',
        ])
    });
    (second || bare_room(tail).is_some_and(|n| n >= 3)).then_some(name.len())
}

fn factory_id(text: &str) -> Option<usize> {
    let id = FACTORY_ID.find(text)?;
    if id.as_str().ends_with(|c: char| c.is_ascii_alphanumeric())
        && text[id.end()..].starts_with(|c: char| c.is_ascii_alphanumeric())
    {
        return None;
    }
    Some(id.end())
}

fn next_site(text: &str) -> Option<usize> {
    let site = NEXT_SITE.find(text)?;
    if site
        .as_str()
        .contains(['省', '市', '县', '縣', '乡', '镇', '街', '路'])
    {
        return None;
    }
    let mut tail = &text[site.end()..];
    for _ in 0..4 {
        tail = tail.strip_prefix([',', '/']).unwrap_or(tail);
        if DATE.is_match(tail) {
            break;
        }
        if let Some(m) = SECTION.find(tail) {
            tail = &tail[m.end()..];
            continue;
        }
        if LOT_RANGE.is_match(tail)
            || factory_id(tail).is_some()
            || UNIT.find(tail).is_some_and(|m| {
                m.as_str()
                    .ends_with(['号', '號', '楼', '樓', '幢', '栋', '棟', '室', '座', '#'])
            })
            || bare_room(tail).is_some_and(|len| tail[..len].contains('-'))
        {
            return Some(site.end());
        }
        let part = PART.captures(tail)?;
        if part.name("road").is_none() && part.name("site").is_none() {
            break;
        }
        tail = &tail[part.get(0)?.end()..];
    }
    None
}

// Parentheses often introduce unrelated contact details. Consume only an entire
// recognized building, floor or site, never a partial match inside a note.
fn enclosed(text: &str) -> Option<(usize, bool)> {
    let (inner, _) = text.strip_prefix('(')?.split_once(')')?;
    if inner.is_empty() || inner.chars().count() > 30 {
        return None;
    }
    let mut rest = inner;
    let mut numbered = false;
    while !rest.is_empty() {
        if let Some(len) = factory_id(rest)
            .or_else(|| FLOOR.find(rest).map(|m| m.end()))
            .or_else(|| UNIT.find(rest).map(|m| m.end()))
        {
            numbered = true;
            rest = &rest[len..];
        } else if let Some(m) = SITE.find(rest).or_else(|| FACTORY_KIND.find(rest)) {
            rest = &rest[m.end()..];
        } else {
            let part = PART.captures(rest)?;
            if part.name("site").is_none() && part.name("estate").is_none() {
                return None;
            }
            rest = &rest[part.get(0)?.end()..];
        }
        rest = rest.strip_prefix([',', '/']).unwrap_or(rest);
    }
    Some((inner.len() + 2, numbered))
}

pub(super) fn addresses(view: &View, locations: &[usize], out: &mut Vec<Span>) {
    scan(view, locations, out, false);
}

pub(super) fn detailed_addresses(view: &View, out: &mut Vec<Span>) {
    scan(view, &[], out, true);
}

fn scan(view: &View, locations: &[usize], out: &mut Vec<Span>, require_detail: bool) {
    let mut anchors: Vec<_> = LABEL
        .find_iter(&view.text)
        .map(|m| (m.end(), Anchor::Label))
        .chain(
            AREA.find_iter(&view.text)
                .map(|m| (m.start(), Anchor::Area)),
        )
        .chain(
            BOUNDARY
                .find_iter(&view.text)
                .map(|m| (m.end(), Anchor::Boundary)),
        )
        .chain(view.text.char_indices().filter_map(|(i, c)| {
            (view.gap(i)
                && super::is_han(c)
                && !view.text[..i].ends_with([
                    '\n', '省', '市', '区', '县', '镇', '乡', '村', '街', '路', '号',
                ]))
            .then_some((i, Anchor::Gap))
        }))
        .chain(locations.iter().map(|&i| (view.index(i), Anchor::Location)))
        .collect();
    anchors.sort_unstable_by_key(|&(i, kind)| (i, std::cmp::Reverse(kind)));
    anchors.dedup_by_key(|(i, _)| *i);

    let mut next = 0;
    for (index, &(start, anchor)) in anchors.iter().enumerate() {
        if start < next {
            continue;
        }
        next = start + 1;
        let candidate = prefix(&view.text[start..], 96);
        if candidate.is_empty() {
            continue;
        }
        let (text, ends, lines) = compact(candidate);
        if anchor <= Anchor::Boundary || anchor == Anchor::Label {
            // A row boundary is weaker evidence than an explicit address label,
            // a recognized place or a new row inside its first component.
            let first = PART
                .find(&text)
                .or_else(|| UNIT.find(&text))
                .or_else(|| SECTION.find(&text))
                .or_else(|| SITE.find(&text))
                .map(|m| m.end())
                .or_else(|| residence_name(&text));
            if let Some(first) = first {
                if anchors.get(index + 1).is_some_and(|&(i, kind)| {
                    let end = start + ends[first - 1];
                    if i >= end {
                        return false;
                    }
                    if kind == Anchor::Gap {
                        // A space immediately before a suffix often splits the place name.
                        let tail = &view.text[i..end];
                        return view.text[start..i].chars().nth(1).is_some()
                            && tail.chars().nth(2).is_some()
                            && (anchor != Anchor::Label
                                || tail.ends_with(['省', '市', '县', '縣']));
                    }
                    anchor != Anchor::Label
                        || (kind == Anchor::Area
                            && (view.gap(i) || view.text[..i].ends_with(['为', '至', '是', '\n'])))
                }) {
                    continue;
                }
            } else if anchor <= Anchor::Boundary {
                continue;
            }
        }
        let Some(length) = parse(&text, anchor, &lines, require_detail) else {
            continue;
        };
        let end = start + ends[length - 1];
        let score = if anchor == Anchor::Label { 0.96 } else { 0.89 };
        out.push(view.span(start, end, Kind::Address, score));
        next = end;
    }
}

fn parse(candidate: &str, anchor: Anchor, lines: &[usize], require_detail: bool) -> Option<usize> {
    let text = BREAK
        .find_iter(candidate)
        .find(|m| {
            let before = &candidate[..m.start()];
            if (m.as_str() == "编号"
                && ["厂房", "车间", "仓库"].iter().any(|s| before.ends_with(s)))
                || (m.as_str() == ":" && before.ends_with("编号"))
                || (m.as_str() == "委员会" && before.ends_with("村民"))
                || (m.as_str() == "物流" && SITE.is_match(&candidate[m.start()..]))
            {
                return false;
            }
            !matches!(
                m.as_str(),
                "大学" | "学院" | "学校" | "医院" | "银行" | "公司"
            ) || !candidate[m.end()..].starts_with(['路', '街', '巷', '城'])
        })
        .map_or(candidate, |m| &candidate[..m.start()]);
    let mut rest = text;
    let (mut admin, mut road, mut estate, mut units, mut sites) = (0, 0, 0, 0, 0);
    let mut numbered = false;
    let mut after_number = false;
    let mut factory = false;
    let mut terminal = false;
    let labeled = anchor == Anchor::Label;
    loop {
        let next = if rest.len() == text.len() {
            rest
        } else {
            rest.strip_prefix([',', '/']).unwrap_or(rest)
        };
        let has_context = labeled || admin + road + estate + units + sites > 0;
        if DATE.is_match(next) {
            break;
        }
        if has_context {
            if numbered && (factory || sites > 0) {
                if let Some(tail) = next
                    .strip_prefix(['东', '西', '南', '北'])
                    .and_then(|s| s.strip_prefix('侧'))
                {
                    rest = tail;
                    continue;
                }
            }
            // A second named site may follow a workshop, but it needs its own final number.
            if factory && sites < 4 {
                if let Some(len) = next_site(next) {
                    rest = &next[len..];
                    sites += 1;
                    after_number = true;
                    continue;
                }
            }
            if let Some((len, detail)) = enclosed(next) {
                factory |= next[..len].contains("厂房");
                numbered |= detail;
                units += i32::from(detail);
                sites += i32::from(!detail);
                rest = &next[len..];
                continue;
            }
            let site_unit = || {
                (sites > 0)
                    .then(|| SITE_UNIT.find(next).map(|m| m.end()))
                    .flatten()
            };
            if let Some(len) = factory_id(next).or_else(site_unit) {
                numbered = true;
                factory = true;
                units += 1;
                after_number = false;
                rest = &next[len..];
                continue;
            }
            if let Some(m) = FACTORY_KIND.find(next) {
                if sites + road + units > 0 {
                    sites += 1;
                    factory = true;
                    rest = &next[m.end()..];
                    continue;
                }
            }
            if let Some(m) = LOT_RANGE.find(next) {
                numbered = true;
                units += 1;
                after_number = !m.as_str().ends_with(['楼', '樓']);
                rest = &next[m.end()..];
                continue;
            }
            if let Some(m) = FLOOR.find(next) {
                if !next[m.end()..]
                    .starts_with(['栋', '座', '幢', '区', '号', '號', '#', '室', '单'])
                {
                    numbered = true;
                    units += 1;
                    after_number = false;
                    rest = &next[m.end()..];
                    continue;
                }
            }
        }
        if units == 0 || after_number {
            if let Some(m) = SECTION.find(next) {
                admin += 1;
                rest = &next[m.end()..];
                continue;
            }
            if let Some(m) = SITE.find(next) {
                sites += 1;
                rest = &next[m.end()..];
                continue;
            }
        }
        if after_number || (units == 0 && has_context) {
            if let Some(m) = ANNEX.find(next) {
                let suffix = &next[m.end()..];
                if m.as_str().ends_with(['号', '號', '楼', '院'])
                    || !suffix
                        .starts_with(|c: char| c.is_ascii_digit() || "-/:年月日元件".contains(c))
                {
                    units += 1;
                    numbered = true;
                    after_number = !m.as_str().ends_with('楼');
                    rest = suffix;
                    continue;
                }
            }
        }
        if let Some(m) = UNIT
            .find(next)
            .or_else(|| OCR_UNIT.find(next).filter(|_| has_context))
        {
            if m.as_str().ends_with(['号', '號'])
                && next[m.end()..].starts_with(['线', '線', '机', '段'])
            {
                break;
            }
            units += 1;
            numbered |= !m.as_str().ends_with(['组', '期', '区', '區', '段', '门']);
            rest = &next[m.end()..];
            after_number = m.as_str().ends_with(['号', '號', '院', '弄', '段', '呺']);
            if m.as_str().ends_with(['号', '號']) && road > 0 {
                if let Some(tail) = rest.strip_prefix(['甲', '乙', '丙', '丁']) {
                    if !tail.starts_with(super::is_han) || tail.starts_with(['吗', '呢']) {
                        rest = tail;
                    }
                }
            }
            if m.as_str().ends_with(['室', '房', '铺', '门', '窒', '宣']) {
                terminal = true;
                break;
            }
            continue;
        }

        if estate < 2 && (units == 0 || after_number) {
            if let Some(len) = residence_name(next) {
                let offset = text.len() - next.len();
                if !lines
                    .iter()
                    .any(|&line| line > offset && line < offset + len)
                {
                    estate += 1;
                    after_number = false;
                    rest = &next[len..];
                    continue;
                }
            }
        }

        if units == 0 && estate > 0 && road < 3 {
            if let Some(tail) = next.strip_prefix(['路', '街', '道', '巷']) {
                rest = tail;
                road += 1;
                continue;
            }
        }
        let Some(c) = PART.captures(next) else { break };
        let part = c.get(0).unwrap().as_str();
        let start = text.len() - next.len();
        if lines
            .iter()
            .filter(|&&line| start < line && line < start + part.len())
            .count()
            > 1
        {
            break;
        }
        // A suffix such as 城 or 里 can belong to a county or township name.
        if units + road + estate == 0 && (c.name("estate").is_some() || c.name("road").is_some()) {
            if let Some(tail) = ADMIN_TAIL.find(&next[part.len()..]) {
                admin += 1;
                rest = &next[part.len() + tail.end()..];
                continue;
            }
        }
        if c.name("site").is_some() {
            if sites >= 4 || (units > 0 && !after_number) {
                break;
            }
            sites += 1;
        } else if c.name("admin").is_some() {
            let village_lot = part.ends_with(['村', '屯'])
                && SECTION
                    .find(&next[part.len()..])
                    .is_some_and(|m| UNIT.is_match(&next[part.len() + m.end()..]));
            if (road + estate + units > 0 && !village_lot) || admin >= 8 {
                break;
            }
            if village_lot {
                after_number = true;
                rest = &next[part.len()..];
                admin += 1;
                continue;
            }
            admin += 1;
        } else if c.name("road").is_some() {
            if (units > 0 && !(factory && after_number)) || road >= 3 {
                break;
            }
            road += 1;
        } else {
            let tail = &next[part.len()..];
            if estate >= 2
                || (units > 0 && !after_number)
                || (part.ends_with("中心") && !UNIT.is_match(tail))
            {
                break;
            }
            estate += 1;
        }
        rest = &next[part.len()..];
        after_number = false;
    }
    let detailed = (road + estate + sites > 0 && (units + admin > 0 || labeled))
        || (units > 0 && (admin > 0 || (labeled && numbered) || units >= 2));
    let remainder = &candidate[text.len() - rest.len()..];
    let regional = (admin >= 2
        && anchor > Anchor::Boundary
        && !remainder.starts_with(super::is_han)
        && !text[..text.len() - rest.len()].ends_with("办事处"))
        || (admin >= 1 && labeled);
    if !(detailed || regional)
        || (require_detail && (!numbered || admin + road + estate + sites == 0))
    {
        return None;
    }
    if !terminal && units + estate + road + sites > 0 {
        if let Some(len) = bare_room(remainder) {
            rest = &rest[len..];
        }
    }
    Some(text.len() - rest.len())
}

#[cfg(test)]
#[path = "address_tests.rs"]
mod tests;
