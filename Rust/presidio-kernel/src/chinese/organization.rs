use super::*;

static ORG_LABEL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?:(?:所属|所在|合作|签约|收款|付款|就职|工作|开票|物流)?(?:公司|企业|单位|机构|组织|部门|团队)|",
        r"学校|医院|银行|商户|商家|店铺|网店|门店|卖家|卖方|供货商|供应商|承运商|服务商|经销商|合作伙伴|",
        r"(?:代收|寄件|营业|配送|取件|所属)?网点|开户行|开户银行|",
        r"雇主|就读学校|发票抬头|主办方|合作方|签约方|承运方|服务方|供货方|",
        r"機構|單位|企業|學校|醫院|銀行|商戶|",
        r"(?i-u:(?:company|org(?:ani[sz]ation)?|employer|team|department|dept|institution|affiliation|",
        r"merchant|vendor|partner|supplier|carrier|seller|shop|store|bank|branch|school|university)(?:_?name)?))",
        r#"(?:全称|名称|简称|名稱|簡稱|名)?["”']?([:：=＝为是\n])?["“'「【]?\n?"#
    )).unwrap()
});

pub(super) static ORG_SUFFIX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"公司|集团|集團|合伙企业|事务所|研究院|研究所|银行|銀行|分行|支行|信用社|营业部|",
        r"医院|醫院|卫生院|卫生服务中心|大学|大學|学院|學院|学校|學校|中学|中學|小学|小學|幼儿园|",
        r"人民政府|委员会|委員會|管理局|公安局|税务局|教育局|财政局|人民法院|人民检察院|基金会|协会|",
        r"办事处|派出所|公证处|监管局|人社局|民政局|教育厅|税务分局|公安分局|合作社|出版社|律师事务所"
    ))
    .unwrap()
});

static WORD: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"[\p{Han}A-Za-z0-9()（）&·]+").unwrap());

static FIELD_END: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?:收款人|负责人|开户银行|银行账号|纳税人识别号|税号|商户号|姓名|代收人|联系人|售后人员|",
        r"所属团队|所属部门|团队|职称|职位|岗位|工号|成员|配送员|统一社会信用代码|(?i-u:[a-z][a-z0-9_]*))[:：=＝]"
    )).unwrap()
});

static LEGAL_TAIL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(?:(?:集团|集團|股份)?有限(?:责任|責任)?公司|股份公司|合伙企业|有限合伙|合作社)$")
        .unwrap()
});

// Industry terms also occur in ordinary text. Match abbreviations only in business context.
static SHORT_NAME: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^([\p{Han}A-Za-z]{2,6}?)(信息技术|网络科技|电子商务|智能制造|生物医药|建筑工程|文化传媒|",
        r"医疗器械|新能源|新材料|科技|生物|网络|实业|软件|技术|贸易|材料|智能|物流|数据|建设|",
        r"商贸|电子|信息|文创|证券|控股|投资|资本|教育|医疗|能源|传媒|通信|咨询|设计|金融|工程|制造|电商|",
        r"建筑|运输|快递|电气|机械|工业|保险|药业|医药|环保|文旅|文化|旅游|百货|家居|数码|食品|餐饮|服饰|纺织)"
    )).unwrap()
});

static BUSINESS_ACTION: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:正式|联合|已|今日|近日|共同|将|正在)?(?:发布|宣布|中标|签约|签署|融资|并购|承办|召开|推出|参展|",
        r"披露|招标|上市|招聘|成立|获批|发货|承运|派送|提供|合作|联名|发来|寄出|开具|收款|旗下|入驻|",
        r"任职|就职|工作|担任|(?:的)?(?:员工|同事|负责|团队|部门|经理|总监|代表|供应商|客户|合作伙伴|成员)|",
        r"客服|商家|门店|店铺|网店|(?:官方|自营)?(?:旗舰|专营|专卖)店)"
    )).unwrap()
});

static RELATION: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"就职于?|任职于?|供职于?|入职|就读于|毕业于|隶属于?|受雇于|效力于|来自|转账给|转入|转至|支付给|",
        r"公司名称|工作单位|开户行|委托|加入|拜访|签约|派驻|发货方|合作方|供应商|所属|在|是"
    )).unwrap()
});

static ENGLISH_LINK: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i:from|works?at|at|for|by|to|with|via|join(?:ed)?|employer|vendor|company|team|shop|store|seller|partner|bank|department)$").unwrap()
});

static CONNECTOR: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"以及|携手|联合|与|和|及|&").unwrap());

static ORDINARY_STEM: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:组织|团队|部门|平台|接口|业务|服务|快递|物流|商品|店铺|商家|页面|账户|客户|生产|企业|",
        r"数字|经营|财务|收货|配送|跟踪|追踪|实时|项目|城市|工程|通信|科学|培训|普通|义务|高等|",
        r"安全|远程|在线|专业|现代|未来|移动|智能|电子|社会|联系|无效|新建|本地|正常|同步|导出|导入)$"
    )).unwrap()
});

static GENERIC: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:请|点击|选择|查询|添加|搜索|删除|填写|修改|查看|附近|打开|正在|如何|是否|暂无|未填写|未选择|没有|",
        r"我的|您的|这是|所有|其他|当前|默认|系统|用户|个人|订单|交易|基础|示例|测试|更新|加载|保存|下载|上传|",
        r"最新|历史|统计|行业|公共|相关|全部|更多|支持的|提供的)|",
        r"^(?i:bank|vendor|company|merchant|school|employer|organi[sz]ation|team|dept|department|shop|store|seller|supplier)\p{Han}|",
        r"^(?:快递|物流|网点|公司|企业|机构|团队|部门|商家|店铺)(?:查询|状态|详情|信息|列表|管理|设置|地址|服务|成员|建设|名称|简介)$|",
        r"^(?:店铺|门店|网店|团队|部门|旗舰店|官方旗舰店|自营店|售后服务|联系商家|联系卖家|进店逛逛)$|",
        r"^(?:简称|全称|必填项|不适用|可选|不填|未配置|写字楼|办公楼|快递|快递公司|物流公司|快递服务|",
        r"营业网点|开户行|商家|商户|供应商|联系人|有限责任公司|股份有限公司|有限公司|股份|有限责任|有限|",
        r"营业部|人民政府|管理局|委员会|组织机构|工作单位|大数据|数据|建设|物流|个人信息|网络科技|网络|",
        r"责任公司|責任公司|股份公司|营业厅|分公司|总公司|公司全称|合作企业|新建公司|软件|科技|人工智能|电子商务)$|",
        r"(?:不能为空|不可为空|未填写|未设置|加载失败|请选择|请填写|待填写)$"
    )).unwrap()
});

pub(super) fn plausible_org(s: &str) -> bool {
    (2..=50).contains(&s.chars().count())
        && s.chars().any(is_han)
        && !s.contains(['\n', '：', ':', '='])
        && !placeholder(s)
        && !GENERIC.is_match(s)
}

fn legal_tail(view: &View, end: usize, value: &str) -> usize {
    let Some(next) = view.text[end..].strip_prefix('\n') else {
        return end;
    };
    let next = prefix(next, 16)
        .split(['\n', '。', '，', ',', '；', ';'])
        .next()
        .unwrap_or("");
    let continuation = LEGAL_TAIL.is_match(next)
        || (value.ends_with("有限") && matches!(next, "责任公司" | "責任公司"))
        || (next == "公司"
            && ["有限", "股份", "责任", "責任"]
                .iter()
                .any(|suffix| value.ends_with(suffix)));
    if continuation && !value.ends_with("公司") {
        end + 1 + next.len()
    } else {
        end
    }
}

fn labeled(view: &View) -> Vec<(usize, &str)> {
    let mut labels = Vec::new();
    for captures in ORG_LABEL.captures_iter(&view.text) {
        let label = captures.get(0).unwrap();
        let separator = captures.get(1).map(|m| m.as_str());
        if separator.is_none() && !view.gap(label.end()) {
            continue;
        }
        if label
            .as_str()
            .starts_with(|c: char| c.is_ascii_alphabetic())
            && !view.gap(label.start())
            && view.text[..label.start()].ends_with(|c: char| c.is_ascii_alphanumeric() || c == '_')
        {
            continue;
        }
        // Do not interpret a name ending in a legal suffix as a label on the preceding row.
        if label.start() != 0
            && !view.gap(label.start())
            && view.text[..label.start()].ends_with(is_han)
            && (matches!(separator, None | Some("\n")) || ORG_SUFFIX.is_match(label.as_str()))
        {
            continue;
        }
        let value = field(prefix(&view.text[label.end()..], 51));
        let value = FIELD_END.find(value).map_or(value, |m| &value[..m.start()]);
        let Some(m) = WORD.find(value).filter(|m| m.start() == 0) else {
            continue;
        };
        labels.push((label.end(), m.as_str()));
    }
    labels
}

fn short_name(word: &str) -> Option<(&str, &str)> {
    let caps = SHORT_NAME.captures(word)?;
    let stem = caps.get(1)?.as_str();
    if (!plausible_org(stem) && !stem.chars().all(|c| c.is_ascii_uppercase()))
        || ORDINARY_STEM.is_match(stem)
        || ORG_SUFFIX.is_match(stem)
        || CONNECTOR
            .find_iter(stem)
            .any(|m| stem[..m.start()].chars().count() >= 2 && stem[m.end()..].chars().count() >= 2)
    {
        return None;
    }
    Some((caps.get(0)?.as_str(), caps.get(2)?.as_str()))
}

fn has_name(word: &str, require_end: bool) -> bool {
    if word.len() > 200 {
        return false;
    }
    short_name(word).is_some_and(|(name, _)| !require_end || name.len() == word.len())
        || ORG_SUFFIX
            .find_iter(word)
            .any(|s| (!require_end || s.end() == word.len()) && plausible_org(&word[..s.start()]))
}

fn context_start(view: &View, offset: usize, word: &str) -> usize {
    let Some(first) = word.find(is_han) else {
        return 0;
    };
    if first > 0 && view.gap(offset + first) && ENGLISH_LINK.is_match(&word[..first]) {
        return first;
    }
    // Preserve lexical prefixes such as 向阳 while skipping a separated preposition.
    if let Some(after) = word.strip_prefix(['向', '给', '与', '从', '由', '至', '在']) {
        let start = word.len() - after.len();
        if view.gap(offset + start) {
            return start;
        }
    }
    let before = RELATION
        .find_iter(word)
        .take_while(|m| !has_name(&word[..m.start()], true))
        .map(|m| m.end())
        .last()
        .unwrap_or(0);
    if word[before..].chars().take(4).count() >= 4 {
        before
    } else {
        0
    }
}

struct Search<'a> {
    view: &'a View,
    model: &'a [Span],
    out: &'a mut Vec<Span>,
}

impl Search<'_> {
    fn scan(&mut self, offset: usize, word: &str, labeled: bool) {
        let context = if labeled {
            0
        } else {
            context_start(self.view, offset, word)
        };
        let mut related = context > 0
            || self.view.text[..offset].ends_with('、')
            || self.view.text[offset + word.len()..].starts_with('、');
        let mut base = context;
        for sep in CONNECTOR.find_iter(&word[context..]) {
            let end = context + sep.start();
            let next = context + sep.end();
            let left = &word[base..end];
            if has_name(left, true) && has_name(prefix(&word[next..], 50), false) {
                self.name(offset + base, left, labeled, true);
                related = true;
                base = next;
            }
        }
        self.name(offset + base, &word[base..], labeled, related);
    }

    fn name(&mut self, offset: usize, word: &str, labeled: bool, related: bool) {
        let view = self.view;
        if !word.chars().any(is_han) {
            return;
        }
        let tail = legal_tail(view, offset + word.len(), word);
        if tail > offset + word.len() && plausible_org(word) {
            self.out
                .push(view.span(offset, tail, Kind::Organization, 0.96));
            return;
        }
        let strong = ORG_SUFFIX.find_iter(word).last();
        if let Some((name, industry)) = short_name(word) {
            let end = offset + name.len();
            let after = &word[name.len()..];
            let action = BUSINESS_ACTION.is_match(after);
            let separated = view.gap(end) && strong.is_none();
            let partial = self.model.iter().any(|span| {
                span.start == view.source[offset] && span.end <= view.source[end - 1] + 1
            });
            let standalone = matches!(
                industry,
                "商贸"
                    | "实业"
                    | "证券"
                    | "控股"
                    | "物流"
                    | "文创"
                    | "生物医药"
                    | "传媒"
                    | "药业"
                    | "医药"
                    | "科技"
                    | "家居"
                    | "数码"
            );
            if action
                || ((after.is_empty() || separated)
                    && (labeled || related || partial || standalone))
            {
                let score = if labeled || related || action || partial {
                    0.96
                } else {
                    0.81
                };
                self.out
                    .push(view.span(offset, end, Kind::Organization, score));
                return;
            }
        }
        if labeled && plausible_org(word) {
            self.out
                .push(view.span(offset, offset + word.len(), Kind::Organization, 0.96));
            return;
        }
        let Some(suffix) = strong else {
            return;
        };
        let head = &word[..suffix.start()];
        let value = &word[..suffix.end()];
        if !(2..=44).contains(&head.chars().count())
            || !plausible_org(value)
            || !plausible_org(head)
            || head.contains(['路', '号', '室'])
        {
            return;
        }
        let hit = view.span(offset, offset + suffix.end(), Kind::Organization, 0.87);
        if related
            || !self.model.iter().any(|p| {
                p.kind == Kind::Organization
                    && p.start > hit.start
                    && p.end == hit.end
                    && !view.text[offset..view.index(p.start)].ends_with(['省', '市', '区', '县'])
            })
        {
            self.out.push(hit);
        }
    }
}

// Restore an adjacent upper division only when NER already found a subordinate
// division inside the organization. A standalone place stays under the address switch.
pub(super) fn attach_administrative_prefixes(
    view: &View,
    model: &mut [Span],
    divisions: &mut [(usize, usize)],
) {
    static LOCAL_UNIT: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"^\p{Han}{1,8}(?:市|县|縣|区|區|镇|鎮|乡|鄉|旗|街道)\p{Han}{2,}$").unwrap()
    });
    divisions.sort_unstable();
    for hit in model.iter_mut().filter(|s| s.kind == Kind::Organization) {
        let mut start = view.index(hit.start);
        if !LOCAL_UNIT.is_match(&view.text[start..view.index(hit.end)]) {
            continue;
        }
        for _ in 0..3 {
            if view.gap(start) {
                break;
            }
            let Ok(i) = divisions.binary_search_by_key(&start, |&(end, _)| end) else {
                break;
            };
            start = divisions[i].1;
            hit.start = view.source[start];
        }
    }
}

pub(super) fn organizations(view: &View, model: &[Span], out: &mut Vec<Span>) {
    let mut search = Search { view, model, out };
    let mut labels = labeled(view).into_iter().peekable();
    for m in WORD.find_iter(&view.text) {
        // Removing OCR spaces can join the field label and its value into one word.
        let mut explicit = false;
        while let Some(&(start, value)) = labels.peek() {
            if start >= m.end() {
                break;
            }
            search.scan(start, value, true);
            labels.next();
            explicit = true;
        }
        if !explicit {
            search.scan(m.start(), m.as_str(), false);
        }
    }
}

#[cfg(test)]
#[path = "organization_tests.rs"]
mod tests;
