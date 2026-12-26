use std::sync::Arc;

use crate::pattern::{EntityRecognizer, Pattern, PatternRecognizer};

fn is_placeholder(value: &str) -> bool {
    value.starts_with("${")
        || value.starts_with("[REDACTED")
        || value.chars().all(|c| matches!(c, '*' | '•' | '●'))
        || matches!(
            value.to_ascii_lowercase().as_str(),
            "true"
                | "false"
                | "null"
                | "none"
                | "required"
                | "optional"
                | "redacted"
                | "<redacted>"
        )
}

// Keep labels and values on the same OCR line. Quoted passwords may contain spaces.
fn assignment(label: &str, name: &str, min_length: usize) -> [Pattern; 3] {
    let prefix = format!(r#"(?im)(?:{label})["'”’]?[ \t\u{{3000}}]*[:：=＝][ \t\u{{3000}}]*"#);
    [
        Pattern::must_compile(
            name,
            format!(r#"{prefix}(?P<value>[^\s"'“”‘’,;，；。]{{{min_length},}})"#),
            0.85,
        ),
        Pattern::must_compile(
            format!("{name}_double_quoted"),
            format!(
                r#"{prefix}["“](?P<value>(?:[^"\\\r\n”]|\\[^\r\n]){{{min_length},}})(?:["”]|\r?$)"#
            ),
            0.85,
        ),
        Pattern::must_compile(
            format!("{name}_single_quoted"),
            format!(r"{prefix}['‘](?P<value>[^'\r\n’]{{{min_length},}})(?:['’]|\r?$)"),
            0.85,
        ),
    ]
}

pub fn recognizers() -> Vec<Arc<dyn EntityRecognizer>> {
    vec![
        // Only span payload lines. A second pane may sit between the PEM delimiters.
        Arc::new(
            PatternRecognizer::new(
                "PRIVATE_KEY",
                "PrivateKeyRecognizer",
                vec![
                    Pattern::must_compile(
                        "pem_private_key_block",
                        r"-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----[ \t]*\r?\n[ \t]*(?P<value>(?:[A-Za-z0-9+/]{16,}={0,2}[ \t]*\r?\n[ \t]*)*[A-Za-z0-9+/]{2,}={0,2})[ \t]*\r?\n[ \t]*-----END (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----",
                        1.0,
                    ),
                    Pattern::must_compile(
                        "pem_clipped_at_bottom",
                        r"(?m)-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----[ \t]*\r?\n[ \t]*(?P<value>[A-Za-z0-9+/]{16,}={0,2}(?:[ \t]*\r?\n[ \t]*[A-Za-z0-9+/]{16,}={0,2})*)[ \t]*\r?$",
                        0.95,
                    ),
                ],
            )
            .with_context(["private", "key", "pem", "ssh", "cert", "tls", "ssl"]),
        ),
        Arc::new(
            PatternRecognizer::new(
                "JWT_TOKEN",
                "JwtRecognizer",
                vec![Pattern::must_compile(
                    "jwt_compact",
                    r"(?-u:\b)eyJ[A-Za-z0-9_\-]{8,}\.eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}",
                    0.95,
                )],
            )
            .with_context(["jwt", "bearer", "token", "auth", "id_token", "access_token"]),
        ),
        Arc::new(
            PatternRecognizer::new(
                "API_KEY",
                "ApiKeyRecognizer",
                vec![
                    Pattern::must_compile(
                        "openai_key",
                        r"(?-u:\b)sk-(?:proj-|svcacct-|admin-)?[A-Za-z0-9_\-]{20,}",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "anthropic_key",
                        r"(?-u:\b)sk-ant-(?:api03|admin01)-[A-Za-z0-9_\-]{20,}",
                        0.98,
                    ),
                    Pattern::must_compile(
                        "aws_access_key_id",
                        r"(?-u:\b)AKIA[0-9A-Z]{16}(?-u:\b)",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "gcp_api_key",
                        r"(?-u:\b)(?P<value>AIza[0-9A-Za-z_\-]{35})(?:[^A-Za-z0-9_-]|$)",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "github_token",
                        r"(?-u:\b)(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36,}",
                        0.98,
                    ),
                    Pattern::must_compile(
                        "github_fine_grained_pat",
                        r"(?-u:\b)github_pat_[A-Za-z0-9_]{22,}",
                        0.98,
                    ),
                    Pattern::must_compile(
                        "slack_token",
                        r"(?-u:\b)xox(?:b|p|a|r|s)-[0-9A-Za-z\-]{10,}",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "stripe_key",
                        r"(?-u:\b)(?:sk|pk|rk)_(?:live|test)_[0-9A-Za-z]{16,}",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "twilio_key",
                        r"(?-u:\b)(?:AC|SK)[0-9a-fA-F]{32}(?-u:\b)",
                        0.8,
                    ),
                    Pattern::must_compile(
                        "telegram_bot_token",
                        r"(?-u:\b)(?P<value>[0-9]{8,10}:AA[A-Za-z0-9_\-]{33})(?:[^A-Za-z0-9_-]|$)",
                        0.95,
                    ),
                ]
                .into_iter()
                .chain(assignment(
                    r"(?:^|[^A-Za-z0-9_?&/-])(?:api[-_ ]?key|secret[-_ ]?key|access[-_ ]?token|refresh[-_ ]?token|client[-_ ]?secret|auth[-_ ]?token|token)|密钥|密鑰|金鑰|令牌",
                    "generic_labeled_api_key", 8,
                ))
                .chain(assignment(
                    r"(?-u:\b)(?:password|passwd|pwd|secret)|密码|密碼|口令",
                    "password_assignment", 4,
                ))
                .collect(),
            )
            .with_context([
                "api", "key", "token", "secret", "credential", "bearer", "openai", "aws",
                "gcp", "github", "stripe", "slack", "env", "dotenv", "密钥",
            ])
            .with_invalidator(|s| Some(s.starts_with("sk-ssh-") || s.starts_with("sk-ecdsa-") || is_placeholder(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "CLOUD_SECRET",
                "CloudSecretRecognizer",
                vec![
                    Pattern::must_compile(
                        "aws_temporary_or_role_id",
                        r"(?-u:\b)(?:ASIA|AIDA|AROA|AIPA|ANPA|ANVA)[0-9A-Z]{16}(?-u:\b)",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "developer_token",
                        r"(?-u:\b)(?:(?:hf|npm)_[A-Za-z0-9]{20,}|pypi-[A-Za-z0-9_-]{30,}|(?:glpat-|dckr_pat_|vercel_|tskey-(?:auth|api)-)[A-Za-z0-9_-]{16,}|whsec_[A-Za-z0-9]{20,}|sbp_[a-f0-9]{32,}|SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{20,}|LTAI[A-Za-z0-9]{12,20}|AKID[A-Za-z0-9]{24,36}|AKLT[A-Za-z0-9_-]{16,})",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "webhook",
                        r#"(?i)(?-u:\b)https?://(?:hooks\.slack\.com/services/|discord(?:app)?\.com/api/webhooks/|open\.feishu\.cn/open-apis/bot/v2/hook/|webhook\.office\.com/webhookb2/)[^\s<>"']+"#,
                        0.9,
                    ),
                    Pattern::must_compile(
                        "db_connection_uri_with_creds",
                        r"(?i)(?-u:\b)(?:postgres(?:ql)?|mysql|mariadb|mongodb(?:\+srv)?|redis|rediss|amqp|amqps|mssql|sqlserver)://[^\s:@/'\x22]+:[^\s@/'\x22]+@[^\s/'\x22]+",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "aws_secret_access_key_labeled",
                        r"(?i)(?-u:\b)aws[_\-]?secret[_\-]?access[_\-]?key[ \t]*[:=：＝][ \t]*['\x22]?(?P<value>[A-Za-z0-9/+=]{40,})",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "azure_connection_string",
                        r"(?i)(?-u:\b)AccountKey=(?P<value>[A-Za-z0-9+/=]{44,})",
                        0.95,
                    ),
                ]
                .into_iter()
                .chain(assignment(
                    r"(?-u:\b)(?:db|database|redis|mysql|postgres)[_-](?:pass|password|pwd)",
                    "database_password_assignment", 4,
                ))
                .collect(),
            )
            .with_context([
                "database", "postgres", "mysql", "redis", "mongo", "aws", "azure", "secret",
                "password", "env", "connection",
            ])
            .with_invalidator(|s| Some(is_placeholder(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "AUTH_CODE_LICENSE",
                "AuthCodeLicenseRecognizer",
                vec![
                    Pattern::must_compile(
                        "otp_labeled",
                        r"(?i)(?:(?-u:\b)(?:otp|verification[ \t]+code|2fa|mfa|passcode|pin[ \t]+code)|验证码|驗證碼|动态码|動態碼|校验码|校驗碼)[ \t\u{3000}]*(?:为|為|是|is)?[ \t\u{3000}]*[:：=＝#-]?[ \t\u{3000}]*(?P<value>[0-9]{3} [0-9]{3}|[0-9]{4,8})(?-u:\b)",
                        0.85,
                    ),
                    Pattern::must_compile(
                        "license_key_segments",
                        r"(?-u:\b)[A-Z0-9]{4,5}(?:-[A-Z0-9]{4,5}){3,4}(?-u:\b)",
                        0.45,
                    ),
                ],
            )
            .with_context([
                "otp", "2fa", "mfa", "code", "license", "serial", "activation", "验证码",
                "激活码", "序列号",
            ])
            .with_invalidator(|s| {
                let license = s.contains('-');
                let mixed = s.bytes().any(|b| b.is_ascii_alphabetic()) && s.bytes().any(|b| b.is_ascii_digit());
                Some(license && !mixed)
            }),
        ),
        Arc::new(
            PatternRecognizer::new(
                "LOCAL_PATH_INTRANET",
                "LocalPathIntranetRecognizer",
                vec![
                    Pattern::must_compile(
                        "unix_user_path",
                        r#"(?:^|[\s'"(])(?P<value>/(?:Users|home)/[A-Za-z0-9._\-]+(?:/[A-Za-z0-9._\-/@+]+)*)"#,
                        0.8,
                    ),
                    Pattern::must_compile(
                        "windows_user_path",
                        r#"(?:^|[\s'"(])(?P<value>[A-Za-z]:\\Users\\[A-Za-z0-9._\-]+(?:\\[A-Za-z0-9._\- ]+)*)"#,
                        0.8,
                    ),
                    Pattern::must_compile(
                        "intranet_domain",
                        r"(?i)(?-u:\b)[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.(?:internal|corp|local|lan|intranet|home\.arpa)(?-u:\b)",
                        0.75,
                    ),
                ],
            )
            .with_context(["path", "home", "intranet", "corp", "local", "ssh", "vpn"]),
        ),
    ]
}
