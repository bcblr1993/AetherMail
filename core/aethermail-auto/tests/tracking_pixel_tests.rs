use aethermail_auto::MailAutoProcessor;
use aethermail_types::AutoProcessor;

#[test]
fn au02_strips_1x1_0x0_hidden_and_tracker_domain_pixels_while_preserving_content_images() {
    let processor = MailAutoProcessor::new();
    let html = r#"
        <html>
          <body>
            <h1>Hello 世界</h1>
            <img src="cid:company-logo@aether" width="160" height="48" alt="Logo">
            <img src="https://cdn.example.com/hero.jpg" width="600" height="300" alt="Hero">
            <img src="https://analytics.example.org/beacon?id=1" width="1" height="1" alt="">
            <img src="https://metrics.example.org/px" width="0" height="0">
            <img src="https://hidden.example.org/t.png" style="display:none; width:10px; height:10px;">
            <img src="https://hidden2.example.org/v.png" style="visibility: hidden; opacity: 0">
            <img src="https://css1x1.example.org/b.gif" style="width: 1px; height: 1px;">
            <img src="https://pixel.example/open?u=42">
            <img src="https://open.track/e/abc123">
            <img src="https://u12345.ct.sendgrid.net/wf/open?upn=xyz">
            <p>Body stays intact.</p>
          </body>
        </html>
    "#;

    let (clean, stripped_count) = processor.strip_tracking_pixels(html);

    assert_eq!(stripped_count, 8, "all 8 tracking beacons should be stripped");
    assert!(clean.contains("cid:company-logo@aether"));
    assert!(clean.contains("https://cdn.example.com/hero.jpg"));
    assert!(clean.contains("Hello 世界"));
    assert!(clean.contains("Body stays intact."));

    for tracker in [
        "analytics.example.org",
        "metrics.example.org",
        "hidden.example.org",
        "hidden2.example.org",
        "css1x1.example.org",
        "pixel.example",
        "open.track",
        "sendgrid.net/wf/open",
    ] {
        assert!(
            !clean.contains(tracker),
            "tracker {tracker} should not appear in cleaned HTML"
        );
    }
}

#[test]
fn au02_handles_clean_html_with_zero_stripped_and_preserves_utf8() {
    let processor = MailAutoProcessor::new();
    let html = "<div><p>招商银行电子账单：本期应还 ¥3,482.50</p><img src=\"cid:seal\" width=\"120\" height=\"120\"></div>";

    let (clean, stripped_count) = processor.strip_tracking_pixels(html);
    assert_eq!(stripped_count, 0);
    assert!(clean.contains("招商银行电子账单：本期应还 ¥3,482.50"));
    assert!(clean.contains("cid:seal"));
}

#[test]
fn au02_strips_known_tracker_domains_like_mailtrack_and_mailchimp() {
    let processor = MailAutoProcessor::new();
    let html = r#"
        <p>Hi there,</p>
        <img src="https://mailtrack.io/trace/mail/abcdef123456.png">
        <img src="https://example.us10.list-manage.com/track/open.php?u=1&id=2">
        <img src="https://t.sidekickopen08.com/e1t/o/5/f18dQhb0S7ks8dDMPb?si=1">
        <img src="https://images.unsplash.com/photo-123?w=800" width="800" height="450">
    "#;

    let (clean, stripped_count) = processor.strip_tracking_pixels(html);
    assert_eq!(stripped_count, 3);
    assert!(!clean.contains("mailtrack.io"));
    assert!(!clean.contains("list-manage.com/track/open"));
    assert!(!clean.contains("sidekickopen"));
    assert!(clean.contains("images.unsplash.com/photo-123"));
}

#[test]
fn au08_border_width_1px_is_not_mistaken_for_tracking_pixel() {
    let processor = MailAutoProcessor::new();
    let html = r#"<img src="https://cdn.example.com/banner.png" style="border-width: 1px; line-height: 1px;" width="600" height="200">"#;
    let (clean, stripped_count) = processor.strip_tracking_pixels(html);
    assert_eq!(stripped_count, 0);
    assert!(clean.contains("banner.png"));
}
