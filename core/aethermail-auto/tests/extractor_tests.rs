use aethermail_auto::MailAutoProcessor;
use aethermail_types::{
    AttachmentMeta, AutoProcessor, EmailAddress, ExtractionData, ExtractionKind, MessageCategory,
    MessageDetail, MessageSummary,
};
use chrono::Utc;

fn make_message(
    subject: &str,
    from_name: Option<&str>,
    from_addr: &str,
    text_body: &str,
    attachments: Vec<AttachmentMeta>,
) -> MessageDetail {
    let now = Utc::now();
    MessageDetail {
        summary: MessageSummary {
            id: "msg-1".to_string(),
            account_id: "acc-1".to_string(),
            folder_id: "inbox".to_string(),
            thread_id: None,
            remote_id: "rem-1".to_string(),
            uid: Some(1),
            message_id_header: None,
            subject: subject.to_string(),
            from: EmailAddress {
                name: from_name.map(str::to_string),
                address: from_addr.to_string(),
            },
            to: vec![EmailAddress {
                name: None,
                address: "me@aether.test".to_string(),
            }],
            snippet: text_body.chars().take(120).collect(),
            received_at: now,
            sent_at: Some(now),
            is_read: false,
            is_starred: false,
            has_attachments: !attachments.is_empty(),
            category: MessageCategory::Normal,
            labels: Vec::new(),
            tracking_pixels_stripped: 0,
        },
        cc: Vec::new(),
        bcc: Vec::new(),
        reply_to: Vec::new(),
        text_body: Some(text_body.to_string()),
        html_body: None,
        sanitized_html_body: None,
        raw_blake3_hash: "0".repeat(64),
        attachments,
        extraction: None,
        headers: Vec::new(),
    }
}

#[test]
fn au03_extracts_cn_and_en_numeric_and_alphanumeric_otps_with_service_and_expiry() {
    let processor = MailAutoProcessor::new();

    // CN 6-digit + 5 minutes expiry
    let cn_msg = make_message(
        "【阿里云】登录验证码",
        Some("阿里云"),
        "noreply@notice.aliyun.com",
        "您的登录验证码是 482910，5分钟内有效，请勿泄露给他人。",
        vec![],
    );
    let cn_ext = processor.extract(&cn_msg).expect("should extract CN OTP");
    assert_eq!(cn_ext.kind, ExtractionKind::Otp);
    match cn_ext.data {
        ExtractionData::Otp(otp) => {
            assert_eq!(otp.code, "482910");
            assert_eq!(otp.expires_in_seconds, Some(300));
            assert!(otp
                .service_name
                .as_deref()
                .unwrap_or("")
                .contains("阿里云"));
            assert!(otp.confidence >= 0.7);
        }
        other => panic!("expected Otp extraction, got {other:?}"),
    }

    // CN 4-digit & 8-digit OTP
    let cn4_msg = make_message(
        "招商银行动态口令",
        Some("招商银行"),
        "service@cmbchina.com",
        "您本次操作的动态口令：7391，10分钟内有效。",
        vec![],
    );
    match processor.extract(&cn4_msg).expect("4-digit CN OTP").data {
        ExtractionData::Otp(otp) => {
            assert_eq!(otp.code, "7391");
            assert_eq!(otp.expires_in_seconds, Some(600));
        }
        other => panic!("expected Otp, got {other:?}"),
    }

    let cn8_msg = make_message(
        "安全中心验证码",
        None,
        "security@qq.com",
        "安全验证码 83920145，有效期15分钟。",
        vec![],
    );
    match processor.extract(&cn8_msg).expect("8-digit CN OTP").data {
        ExtractionData::Otp(otp) => {
            assert_eq!(otp.code, "83920145");
            assert_eq!(otp.expires_in_seconds, Some(900));
        }
        other => panic!("expected Otp, got {other:?}"),
    }

    // EN GitHub OTP
    let en_msg = make_message(
        "[GitHub] Please verify your device",
        Some("GitHub"),
        "noreply@github.com",
        "Your GitHub verification code is 918273. It expires in 10 minutes.",
        vec![],
    );
    match processor.extract(&en_msg).expect("EN GitHub OTP").data {
        ExtractionData::Otp(otp) => {
            assert_eq!(otp.code, "918273");
            assert_eq!(otp.service_name.as_deref(), Some("GitHub"));
            assert_eq!(otp.expires_in_seconds, Some(600));
        }
        other => panic!("expected Otp, got {other:?}"),
    }

    // Alphanumeric OTP
    let alpha_msg = make_message(
        "Sign in to Notion",
        Some("Notion"),
        "notify@mail.notion.so",
        "Use one-time verification code A7K9M2 to sign in. Valid for 1 hour.",
        vec![],
    );
    match processor.extract(&alpha_msg).expect("Alphanumeric OTP").data {
        ExtractionData::Otp(otp) => {
            assert_eq!(otp.code, "A7K9M2");
            assert_eq!(otp.service_name.as_deref(), Some("Notion"));
            assert_eq!(otp.expires_in_seconds, Some(3600));
        }
        other => panic!("expected Otp, got {other:?}"),
    }
}

#[test]
fn au03_otp_extractor_rejects_years_amounts_order_ids_and_phones() {
    let processor = MailAutoProcessor::new();

    let negatives = vec![
        make_message(
            "2026 Annual Engineering Summit",
            Some("Conference"),
            "events@example.com",
            "Join us in room 2026 at 1400 hours on December 4, 2026.",
            vec![],
        ),
        make_message(
            "订单确认通知",
            Some("商城"),
            "orders@shop.example",
            "您的订单号 202612040001 已确认，联系电话 4008208888，邮编 100080。",
            vec![],
        ),
        make_message(
            "Project weekly digest",
            Some("Team"),
            "team@company.com",
            "Build #4829 passed with 1200 unit tests in 2026.",
            vec![],
        ),
    ];

    for msg in negatives {
        let res = processor.extract(&msg);
        assert!(
            !matches!(
                res.as_ref().map(|e| e.kind),
                Some(ExtractionKind::Otp)
            ),
            "false positive OTP on subject {:?}: got {:?}",
            msg.summary.subject,
            res
        );
    }
}

#[test]
fn au04_extracts_cn_and_en_bills_and_electronic_invoices() {
    let processor = MailAutoProcessor::new();

    // 1. 招商银行 CNY bill
    let cmb = make_message(
        "招商银行信用卡电子账单",
        Some("招商银行信用卡"),
        "cc@cmbchina.com",
        "尊敬的客户，您2026年12月账单已出，本期应还 ¥3,482.50，最后还款日 2026-12-25。",
        vec![],
    );
    let cmb_ext = processor.extract(&cmb).expect("CMB bill should extract");
    assert_eq!(cmb_ext.kind, ExtractionKind::Bill);
    match cmb_ext.data {
        ExtractionData::Bill(b) => {
            assert_eq!(b.amount, "3482.50");
            assert_eq!(b.amount_minor_units, Some(348250));
            assert_eq!(b.currency, "CNY");
            assert!(b.merchant.as_deref().unwrap_or("").contains("招商银行"));
            assert_eq!(b.due_date.as_deref(), Some("2026-12-25"));
        }
        other => panic!("expected Bill, got {other:?}"),
    }

    // 2. 支付宝 & 微信账单
    let alipay = make_message(
        "支付宝月度消费账单",
        Some("支付宝"),
        "service@alipay.com",
        "您本月共支出 ¥1,280.00，点击查看详情。",
        vec![],
    );
    match processor.extract(&alipay).expect("Alipay bill").data {
        ExtractionData::Bill(b) => {
            assert_eq!(b.amount, "1280.00");
            assert_eq!(b.amount_minor_units, Some(128000));
            assert_eq!(b.currency, "CNY");
            assert!(b.merchant.as_deref().unwrap_or("").contains("支付宝"));
        }
        other => panic!("expected Bill, got {other:?}"),
    }

    let wechat = make_message(
        "微信支付电子凭证",
        Some("微信支付"),
        "wechatpay@tencent.com",
        "付款成功，支付金额 ￥68.50，商户：瑞幸咖啡。",
        vec![],
    );
    match processor.extract(&wechat).expect("WeChat Pay bill").data {
        ExtractionData::Bill(b) => {
            assert_eq!(b.amount, "68.50");
            assert_eq!(b.amount_minor_units, Some(6850));
            assert_eq!(b.currency, "CNY");
        }
        other => panic!("expected Bill, got {other:?}"),
    }

    // 3. Apple Store + PDF invoice attachment
    let apple = make_message(
        "Your receipt from Apple Store",
        Some("Apple"),
        "no_reply@email.apple.com",
        "Apple Store Order W918273645. Total billed: ¥8,999.00. Electronic invoice attached.",
        vec![AttachmentMeta {
            id: "att-1".to_string(),
            message_id: "msg-1".to_string(),
            filename: "电子发票_AppleStore.pdf".to_string(),
            content_type: "application/pdf".to_string(),
            size_bytes: 120_000,
            content_id: None,
            is_inline: false,
            blake3_hash: "a".repeat(64),
        }],
    );
    match processor.extract(&apple).expect("Apple bill").data {
        ExtractionData::Bill(b) => {
            assert_eq!(b.amount, "8999.00");
            assert_eq!(b.currency, "CNY");
            assert!(b.merchant.as_deref().unwrap_or("").contains("Apple"));
        }
        other => panic!("expected Bill, got {other:?}"),
    }

    // 4. AWS USD invoice with invoice_number & due_date + PDF
    let aws = make_message(
        "AWS Invoice #INV-9910 Available",
        Some("Amazon Web Services"),
        "no-reply-aws@amazon.com",
        "AWS Invoice #INV-9910 for billing period 2026-11. Total Due: $142.80 USD. Due Date: 2026-12-15.",
        vec![AttachmentMeta {
            id: "att-2".to_string(),
            message_id: "msg-1".to_string(),
            filename: "invoice_INV-9910.pdf".to_string(),
            content_type: "application/pdf".to_string(),
            size_bytes: 45_000,
            content_id: None,
            is_inline: false,
            blake3_hash: "b".repeat(64),
        }],
    );
    match processor.extract(&aws).expect("AWS invoice").data {
        ExtractionData::Bill(b) => {
            assert_eq!(b.amount, "142.80");
            assert_eq!(b.amount_minor_units, Some(14280));
            assert_eq!(b.currency, "USD");
            assert_eq!(b.invoice_number.as_deref(), Some("INV-9910"));
            assert_eq!(b.due_date.as_deref(), Some("2026-12-15"));
        }
        other => panic!("expected Bill, got {other:?}"),
    }

    // 5. EUR invoice
    let eur = make_message(
        "Hetzner Invoice R0012345",
        Some("Hetzner Online"),
        "billing@hetzner.com",
        "Invoice #R0012345 Amount Due €29.90, due by 2026-12-20.",
        vec![],
    );
    match processor.extract(&eur).expect("EUR invoice").data {
        ExtractionData::Bill(b) => {
            assert_eq!(b.amount, "29.90");
            assert_eq!(b.amount_minor_units, Some(2990));
            assert_eq!(b.currency, "EUR");
            assert_eq!(b.invoice_number.as_deref(), Some("R0012345"));
        }
        other => panic!("expected Bill, got {other:?}"),
    }
}

#[test]
fn au08_otp_brackets_and_before_keyword_and_bill_cny_rmb_yuan() {
    let processor = MailAutoProcessor::new();

    let bracket_otp = make_message(
        "登录验证",
        Some("TestApp"),
        "noreply@testapp.cn",
        "您的验证码为【654321】，5分钟内有效。",
        vec![],
    );
    match processor.extract(&bracket_otp).expect("bracket OTP").data {
        ExtractionData::Otp(o) => assert_eq!(o.code, "654321"),
        other => panic!("expected Otp, got {other:?}"),
    }

    let before_otp = make_message(
        "Security code",
        Some("Cloud"),
        "no-reply@cloud.example",
        "987654 is your verification code for signing in.",
        vec![],
    );
    match processor.extract(&before_otp).expect("before-keyword OTP").data {
        ExtractionData::Otp(o) => assert_eq!(o.code, "987654"),
        other => panic!("expected Otp, got {other:?}"),
    }

    let rmb_bill = make_message(
        "月度消费账单",
        Some("CloudService"),
        "billing@cloud.cn",
        "本期应还金额 RMB 256.50，请及时处理。",
        vec![],
    );
    match processor.extract(&rmb_bill).expect("RMB bill").data {
        ExtractionData::Bill(b) => {
            assert_eq!(b.currency, "CNY");
            assert_eq!(b.amount, "256.50");
        }
        other => panic!("expected Bill, got {other:?}"),
    }
}

#[test]
fn au05_extracts_logistics_for_sf_jd_zto_yto_sto_ems_cainiao_ups_fedex() {
    let processor = MailAutoProcessor::new();

    let cases = vec![
        (
            "【顺丰速运】快件已揽收",
            "noreply@sf-express.com",
            "您的顺丰快递 SF1029384756123 已揽收，预计 2026-12-06 送达，从深圳发往北京。",
            "SF1029384756123",
            "SF",
        ),
        (
            "京东物流配送通知",
            "notice@jd.com",
            "您的京东包裹 JDVA00123456789 正在派送中，配送员即将联系您。",
            "JDVA00123456789",
            "JD",
        ),
        (
            "中通快递运单更新",
            "service@zto.com",
            "中通快递单号 ZTO78123456789012 已发出，正在运输途中。",
            "ZTO78123456789012",
            "ZTO",
        ),
        (
            "圆通速递通知",
            "notify@yto.net.cn",
            "圆通快递 YT1234567890123 已到达上海转运中心，运输中。",
            "YT1234567890123",
            "YTO",
        ),
        (
            "申通快递提醒",
            "notice@sto.cn",
            "申通快递 STO77301234567890 已签收，感谢使用。",
            "STO77301234567890",
            "STO",
        ),
        (
            "EMS 邮政特快专递",
            "ems@11183.com.cn",
            "您的 EMS 邮件 EM123456789CN 已清关放行，派送中。",
            "EM123456789CN",
            "EMS",
        ),
        (
            "菜鸟裹裹包裹动态",
            "notify@cainiao.com",
            "菜鸟裹裹提醒：运单号 CN8820192837465 已到达代收点，待取件。",
            "CN8820192837465",
            "CAINIAO",
        ),
        (
            "UPS Shipment Notification",
            "pkginfo@ups.com",
            "Your UPS package tracking number 1Z999AA10123456784 is In Transit. Estimated delivery: 2026-12-08.",
            "1Z999AA10123456784",
            "UPS",
        ),
        (
            "FedEx Delivery Update",
            "tracking@fedex.com",
            "FedEx tracking number 784910293847 is Out for Delivery today.",
            "784910293847",
            "FEDEX",
        ),
    ];

    for (subject, sender, body, expected_tracking, expected_code) in cases {
        let msg = make_message(subject, None, sender, body, vec![]);
        let ext = processor
            .extract(&msg)
            .unwrap_or_else(|| panic!("expected logistics extraction for {subject}"));
        assert_eq!(ext.kind, ExtractionKind::Logistics);
        match ext.data {
            ExtractionData::Logistics(log) => {
                assert_eq!(log.tracking_number, expected_tracking);
                assert_eq!(
                    log.carrier_code.as_deref(),
                    Some(expected_code),
                    "carrier_code mismatch for {subject}"
                );
                assert!(log.carrier.is_some(), "carrier name should be populated");
                assert!(log.status.is_some(), "status should be extracted for {subject}");
            }
            other => panic!("expected Logistics, got {other:?}"),
        }
    }
}

#[test]
fn au09_bill_extractor_rejects_credit_limit_and_promo_noise_but_keeps_real_due_amount() {
    let processor = MailAutoProcessor::new();

    // Pure marketing/credit-limit email mentioning "账单" softly should NOT be extracted as a bill.
    let promo = make_message(
        "恭喜获得最高额度 ¥50,000 现金分期优惠券",
        Some("信用卡活动中心"),
        "promo@bank.example",
        "专属福利！最高可借 ¥50,000，限时特惠满1000减100，账单分期享立减红包。",
        vec![],
    );
    assert!(
        !matches!(processor.extract(&promo).map(|e| e.kind), Some(ExtractionKind::Bill)),
        "credit-limit promo email should not trigger false positive bill extraction"
    );

    // Real statement mentioning credit limit FIRST, then actual amount due should pick the due amount.
    let real_with_limit = make_message(
        "招商银行信用卡电子账单",
        Some("招商银行信用卡"),
        "cc@cmbchina.com",
        "尊敬的客户，您的信用额度 ¥50,000.00，本期应还 ¥1,234.50，最后还款日 2026-12-25。",
        vec![],
    );
    match processor.extract(&real_with_limit).expect("real statement").data {
        ExtractionData::Bill(b) => {
            assert_eq!(b.amount, "1234.50");
            assert_eq!(b.currency, "CNY");
        }
        other => panic!("expected Bill with real due amount, got {other:?}"),
    }
}
