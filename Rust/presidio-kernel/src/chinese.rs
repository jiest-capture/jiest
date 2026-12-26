//! HanLP emits person, organization and location. Address is derived locally.

use regex::Regex;
use std::sync::LazyLock;

mod address;
mod organization;
mod person;

use organization::{organizations, plausible_org};
use person::{people, plausible_name};

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) enum Kind {
    Person,
    Organization,
    Location,
    Address,
}

impl Kind {
    fn flag(self) -> u8 {
        match self {
            Kind::Person => 1,
            Kind::Organization => 2,
            Kind::Location | Kind::Address => 4,
        }
    }
}

/// Half-open UTF-8 offsets, in the same text passed to the model.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub(crate) struct Span {
    pub start: usize,
    pub end: usize,
    pub kind: Kind,
    pub score: f32,
}

// Keep separate start and end mappings across omitted OCR whitespace.
struct View {
    text: String,
    source: Vec<usize>,
}

impl View {
    fn new(input: &str, join_lines: bool) -> Self {
        let mut text = String::with_capacity(input.len());
        let mut source = Vec::with_capacity(input.len());
        for (i, ch) in input.char_indices() {
            if ch.is_whitespace() && (join_lines || ch != '\n') {
                continue;
            }
            text.push(ch);
            source.extend(i..i + ch.len_utf8());
        }
        Self { text, source }
    }

    fn span(&self, start: usize, end: usize, kind: Kind, score: f32) -> Span {
        Span {
            start: self.source[start],
            end: self.source[end - 1] + 1,
            kind,
            score,
        }
    }

    fn index(&self, offset: usize) -> usize {
        self.source.partition_point(|&i| i < offset)
    }

    fn gap(&self, byte_idx: usize) -> bool {
        byte_idx > 0
            && byte_idx < self.source.len()
            && self.source[byte_idx - 1] + 1 != self.source[byte_idx]
    }
}

fn prefix(s: &str, chars: usize) -> &str {
    &s[..s.char_indices().nth(chars).map_or(s.len(), |(i, _)| i)]
}

// Form labels and validation states can also receive high model scores.
static FIELD_HINT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:(?:已|未|待)(?:添加|填写|选择|设置|保存|认证|确认|绑定|提交|修改|删除|移除|隐藏|脱敏|验证|通过)|",
        r"(?:内容|字段|格式|输入|填写)?(?:有误|错误|不正确|不合法|不完整|无效|失败|异常|必填)|",
        r"(?:暂时?|当前|此项|此处|系统)?(?:不(?:能|可|得|允许|支持)|请勿|禁止|无法|无权)(?:为空|留空|重复|省略|修改|编辑|删除|更改|查看|访问|操作|获取|提交)|",
        r"(?:正在|等待|后台)?(?:载入|加载|查询|读取|获取|检索|搜索|匹配|更新|校验|上传|保存|审核|同步|提交)(?:中|完成|成功|失败|超时|异常|无(?:记录|结果|数据))|",
        r"(?:与|和|同|沿用|使用|保持)(?:上次|之前|上一次|原有|原来|默认|当前|上述|以上|历史|原始)(?:记录|填写|设置|信息|内容)?(?:相同|一致|不变)?|",
        r"(?:公司|单位|企业|机构|联系|收件|收货|办公|家庭|邮寄|配送)?(?:地址|电话|邮箱|名称|信息|资料|详情|列表|管理|设置|查询)|",
        r"请?(?:重新|点击)?(?:输入|选择|填写|添加|编辑|修改|搜索|查找|删除|设置|上传)(?:姓名|名称|联系人|公司|单位|地址|信息)?)$"
    ))
    .unwrap()
});

fn placeholder(s: &str) -> bool {
    FIELD_HINT.is_match(s)
        || matches!(
            s,
            "姓名"
                | "中文名"
                | "名称"
                | "联系"
                | "联系人"
                | "收件人"
                | "收货人"
                | "地址"
                | "公司"
                | "企业"
                | "机构"
                | "单位"
                | "学校"
                | "大学"
                | "学院"
                | "医院"
                | "银行"
                | "所有人"
                | "全体成员"
                | "管理员"
                | "用户"
                | "系统"
                | "客服"
                | "本人"
                | "其他"
                | "未知"
                | "匿名"
                | "暂无"
                | "保密"
                | "必填"
                | "选填"
                | "未填"
                | "未设置"
                | "未提供"
                | "未公开"
                | "无记录"
                | "无数据"
                | "消息"
                | "订单"
                | "状态"
                | "登录"
                | "发送"
                | "时间"
                | "微信"
                | "支付宝"
                | "金额"
                | "余额"
                | "费用"
                | "单价"
                | "单位名称"
                | "方案"
                | "类型"
                | "原价"
                | "路由"
        )
        || [
            "请输入",
            "请选择",
            "请填写",
            "点击",
            "暂未",
            "未填写",
            "不能为空",
            "不详",
        ]
        .iter()
        .any(|p| s.starts_with(p))
}

static NEXT_FIELD: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"手机|电话|联系方式|联系电话|邮箱|邮编|身份证|订单号|账号|性别|收货地址|收件地址|住址|详细地址|地址|",
        r"(?:姓名|收件人|收货人|联系人|备注|公司|单位|公司名称|开户行|银行|日期|时间|部门|职务|金额)[:：=]"
    )).unwrap()
});

fn field(s: &str) -> &str {
    NEXT_FIELD.find(s).map_or(s, |m| &s[..m.start()])
}

fn is_han(c: char) -> bool {
    matches!(c, '\u{3400}'..='\u{9fff}' | '\u{f900}'..='\u{faff}' | '\u{20000}'..='\u{323af}')
}

/// High-confidence address rules shared by native redaction and Presidio.
/// Both offsets refer to the original UTF-8 bytes. No model is involved.
pub(crate) fn detailed_addresses(text: &str) -> Vec<Span> {
    let mut out = Vec::new();
    if text.chars().any(is_han) {
        address::detailed_addresses(&View::new(text, false), &mut out);
    }
    out
}

pub(crate) fn recognize(text: &str, predictions: Vec<Span>, mask: u8) -> Vec<Span> {
    if mask & 7 == 0 || !text.chars().any(is_han) {
        return Vec::new();
    }
    let view = View::new(text, false);
    let mut model = Vec::new();
    let mut locations = Vec::new();
    let mut administrative = Vec::new();
    for span in predictions {
        let org_context = span.kind == Kind::Location && mask & Kind::Organization.flag() != 0;
        if (!org_context && span.kind.flag() & mask == 0)
            || !(0.55..=1.).contains(&span.score)
            || span.start >= span.end
            || text.get(span.start..span.end).is_none()
        {
            continue;
        }
        let mut start = view.index(span.start);
        let end = view.index(span.end);
        let raw = &view.text[start..end];
        let trimmed = raw.trim_start_matches(['\n', '，', ',', ':', '：']);
        start += raw.len() - trimmed.len();
        let mut value =
            trimmed.trim_end_matches(['\n', '，', ',', ':', '：', '。', '.', '；', ';']);
        if span.kind == Kind::Person
            && value.chars().count() >= 3
            && view.text[end..].starts_with(is_han)
        {
            value = value.trim_end_matches(['在', '是', '说', '和', '与']);
        }
        let accepted = match span.kind {
            Kind::Person => plausible_name(value, false),
            Kind::Organization => plausible_org(value) && value.chars().count() <= 50,
            Kind::Location => {
                locations.push(span.start);
                if org_context && value.ends_with(['省', '市', '州', '县', '区', '區', '旗'])
                {
                    administrative.push((start + value.len(), start));
                }
                false
            }
            Kind::Address => false,
        };
        if accepted {
            model.push(view.span(start, start + value.len(), span.kind, span.score));
        }
    }
    if !administrative.is_empty() {
        organization::attach_administrative_prefixes(&view, &mut model, &mut administrative);
    }
    let mut out = Vec::new();
    if mask & 1 != 0 {
        people(&view, &model, &mut out);
    }
    if mask & 2 != 0 {
        organizations(&view, &model, &mut out);
    }
    if mask & 4 != 0 {
        address::addresses(&view, &locations, &mut out);
    }
    for span in model {
        if !out.iter().any(|rule| {
            rule.score >= 0.94
                && rule.kind != span.kind
                && rule.start <= span.start
                && span.end <= rule.end
        }) {
            out.push(span);
        }
    }
    merge(out)
}

fn merge(mut spans: Vec<Span>) -> Vec<Span> {
    spans.sort_by(|a, b| {
        a.start
            .cmp(&b.start)
            .then_with(|| b.end.cmp(&a.end))
            .then_with(|| b.score.total_cmp(&a.score))
    });
    let mut kept: Vec<Span> = Vec::with_capacity(spans.len());
    for span in spans {
        if let Some(last) = kept.last_mut() {
            if span.start < last.end && span.kind == last.kind {
                last.end = last.end.max(span.end);
                last.score = last.score.max(span.score);
                continue;
            }
            if span.end <= last.end {
                continue;
            }
        }
        kept.push(span);
    }
    kept
}

#[cfg(test)]
mod tests;
