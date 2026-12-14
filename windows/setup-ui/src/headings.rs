//! Portable single source of truth for all `windows/setup-ui` wizard page headings.
//!
//! Shared between `ui.rs` (Windows rendering) and `title_font.rs` (cross-platform SFNT `cmap`
//! audit tests) so the embedded Songti font subset can never drift from any displayed heading.

use crate::progress::OperationKind;

pub const WELCOME_MAINTAIN_HEADING: &str = "管理善解輸入法";
pub const SAME_INSTALLED_HEADING: &str = "這個版本已經裝好了";
pub const NEWER_INSTALLED_HEADING: &str = "已經裝了更新的版本";
pub const NOT_INSTALLED_HEADING: &str = "善解輸入法";
pub const UNINSTALL_CONFIRM_HEADING: &str = "解除安裝善解輸入法";

pub fn welcome_install_heading(ver: &str) -> String {
    format!("善解輸入法 {ver}")
}

pub fn welcome_upgrade_heading(ver: &str) -> String {
    format!("更新善解輸入法 {ver}")
}

/// Representative heading samples covering every `Page` variant and every version-string digit/dot
/// rendered with the embedded Songti title font.
pub fn all_title_heading_samples() -> Vec<String> {
    const SAMPLE_VER: &str = "0123456789.";
    let mut out = vec![
        welcome_install_heading(SAMPLE_VER),
        welcome_upgrade_heading(SAMPLE_VER),
        WELCOME_MAINTAIN_HEADING.to_owned(),
        SAME_INSTALLED_HEADING.to_owned(),
        NEWER_INSTALLED_HEADING.to_owned(),
        NOT_INSTALLED_HEADING.to_owned(),
        UNINSTALL_CONFIRM_HEADING.to_owned(),
    ];
    for op in [
        OperationKind::Install,
        OperationKind::Upgrade,
        OperationKind::Repair,
        OperationKind::Uninstall,
    ] {
        out.push(op.progress_heading().to_owned());
        out.push(op.finish_heading().to_owned());
        out.push(op.error_heading().to_owned());
    }
    out
}
