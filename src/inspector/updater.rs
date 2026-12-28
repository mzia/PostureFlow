use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

pub const APP_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const GITHUB_REPO_URL: &str = "https://github.com/mzia/PostureFlow";

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct UpdateCheckReport {
    pub current_version: String,
    pub repo_path: Option<String>,
    pub branch: String,
    pub detached_head: bool,
    pub local_commit: Option<String>,
    pub remote_commit: Option<String>,
    pub commits_behind: usize,
    pub commits_ahead: usize,
    pub dirty_files_count: usize,
    pub incoming_commits: Vec<String>,
    pub update_available: bool,
    pub fetch_error: Option<String>,
    pub summary: String,
}

/// Validates a POSIX username to prevent path traversal when resolving `SUDO_USER`.
pub fn is_valid_username(user: &str) -> bool {
    !user.is_empty()
        && user.len() <= 64
        && !user.contains("..")
        && user
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.')
}

/// Validates a git branch name to prevent flag/ref injection.
pub fn is_valid_branch_name(branch: &str) -> bool {
    !branch.is_empty()
        && branch.len() <= 128
        && !branch.starts_with('-')
        && !branch.starts_with('/')
        && !branch.ends_with('/')
        && !branch.contains("..")
        && !branch.contains("//")
        && !branch.contains("@{")
        && branch.chars().all(|c| {
            c.is_ascii_alphanumeric() || matches!(c, '/' | '-' | '_' | '.')
        })
}

/// Resolves a user's home directory safely without string-joining untrusted paths.
fn resolve_user_home_for_username(user: &str) -> Option<PathBuf> {
    if !is_valid_username(user) {
        return None;
    }

    #[cfg(target_os = "linux")]
    if let Ok(out) = Command::new("getent").args(["passwd", user]).output() {
        if out.status.success() {
            let line = String::from_utf8_lossy(&out.stdout);
            if let Some(home) = line.trim().split(':').nth(5) {
                if !home.is_empty() {
                    return Some(PathBuf::from(home));
                }
            }
        }
    }

    #[cfg(target_os = "macos")]
    if let Ok(out) = Command::new("dscl")
        .args([".", "-read", &format!("/Users/{}", user), "NFSHomeDirectory"])
        .output()
    {
        if out.status.success() {
            let text = String::from_utf8_lossy(&out.stdout);
            if let Some(home) = text.split_whitespace().nth(1) {
                if !home.is_empty() {
                    return Some(PathBuf::from(home));
                }
            }
        }
    }

    for base in ["/home", "/Users"] {
        let candidate = Path::new(base).join(user);
        if candidate.is_dir() {
            return Some(candidate);
        }
    }

    None
}

/// Verifies that a directory is a genuine, safely owned PostureFlow git repository.
pub fn is_trusted_postureflow_repo(candidate: &Path) -> bool {
    let git_dir = candidate.join(".git");
    let cargo_toml = candidate.join("Cargo.toml");
    if !git_dir.exists() || !cargo_toml.is_file() {
        return false;
    }

    // Confirm this is actually the PostureFlow repository
    let Ok(cargo_content) = fs::read_to_string(&cargo_toml) else {
        return false;
    };
    if !cargo_content.contains("name = \"postureflow\"") {
        return false;
    }

    // Refuse world-writable repository directories (prevents untrusted .git/config injection)
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        for path in [candidate, git_dir.as_path()] {
            let Ok(meta) = fs::metadata(path) else {
                return false;
            };
            if (meta.mode() & 0o002) != 0 {
                return false;
            }
            let euid = unsafe { libc::geteuid() };
            // When unprivileged, require ownership by the current user or root
            if euid != 0 && meta.uid() != euid && meta.uid() != 0 {
                return false;
            }
        }
    }

    true
}

/// Resolves the local PostureFlow git repository path if available.
pub fn locate_git_repo() -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();

    if let Ok(env_repo) = std::env::var("POSTUREFLOW_REPO") {
        let p = PathBuf::from(env_repo);
        if p.is_absolute() {
            candidates.push(p);
        }
    }

    if let Ok(cwd) = std::env::current_dir() {
        candidates.push(cwd.clone());
        if let Some(parent) = cwd.parent() {
            candidates.push(parent.to_path_buf());
        }
    }

    if let Ok(exe) = std::env::current_exe() {
        let mut cur = exe.parent();
        while let Some(dir) = cur {
            candidates.push(dir.to_path_buf());
            cur = dir.parent();
        }
    }

    if let Ok(sudo_user) = std::env::var("SUDO_USER") {
        if sudo_user != "root" {
            if let Some(user_home) = resolve_user_home_for_username(&sudo_user) {
                candidates.push(user_home.join("workspace/PostureFlow"));
                candidates.push(user_home.join("PostureFlow"));
            }
        }
    }

    if let Ok(home) = std::env::var("HOME") {
        let home_path = Path::new(&home);
        candidates.push(home_path.join("workspace/PostureFlow"));
        candidates.push(home_path.join("PostureFlow"));
        candidates.push(home_path.join("Projects/PostureFlow"));
        candidates.push(home_path.join("src/PostureFlow"));
    }

    for candidate in candidates {
        if let Ok(canonical) = fs::canonicalize(&candidate) {
            if is_trusted_postureflow_repo(&canonical) {
                return Some(canonical);
            }
        }
    }

    None
}

fn run_git_status(repo: &Path, args: &[&str]) -> Result<String, String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(args)
        .output()
        .map_err(|e| format!("Failed to execute git: {}", e))?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    } else {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        Err(if err.is_empty() {
            format!("git exited with status {}", out.status)
        } else {
            err
        })
    }
}

fn run_git(repo: &Path, args: &[&str]) -> Option<String> {
    run_git_status(repo, args).ok()
}

/// Checks if updates are available on `origin/<branch>` or GitHub.
pub fn check_for_updates(fetch_remote: bool) -> UpdateCheckReport {
    let mut report = UpdateCheckReport {
        current_version: APP_VERSION.to_string(),
        branch: "main".to_string(),
        ..Default::default()
    };

    if let Some(repo) = locate_git_repo() {
        report.repo_path = Some(repo.display().to_string());

        match run_git(&repo, &["rev-parse", "--abbrev-ref", "HEAD"]) {
            Some(branch) if branch == "HEAD" => {
                report.detached_head = true;
                report.branch = "HEAD".to_string();
            }
            Some(branch) if is_valid_branch_name(&branch) => {
                report.branch = branch;
            }
            _ => {}
        }

        if fetch_remote {
            if let Err(err) = run_git_status(&repo, &["fetch", "origin", "--prune", "--quiet"]) {
                report.fetch_error = Some(err);
            }
        }

        let compare_branch = if report.detached_head {
            "main"
        } else {
            report.branch.as_str()
        };
        let remote_ref = format!("origin/{}", compare_branch);

        report.local_commit = run_git(&repo, &["log", "-1", "--format=%h (%cr) %s", "HEAD"]);
        report.remote_commit = run_git(&repo, &["log", "-1", "--format=%h (%cr) %s", &remote_ref]);

        if let Some(behind_str) = run_git(
            &repo,
            &["rev-list", "--count", &format!("HEAD..{}", remote_ref)],
        ) {
            report.commits_behind = behind_str.parse::<usize>().unwrap_or(0);
        }

        if let Some(ahead_str) = run_git(
            &repo,
            &["rev-list", "--count", &format!("{}..HEAD", remote_ref)],
        ) {
            report.commits_ahead = ahead_str.parse::<usize>().unwrap_or(0);
        }

        if let Some(status_out) = run_git(&repo, &["status", "--porcelain"]) {
            report.dirty_files_count = status_out
                .lines()
                .filter(|line| !line.trim().is_empty())
                .count();
        }

        if report.commits_behind > 0 {
            if let Some(log_out) = run_git(
                &repo,
                &[
                    "log",
                    &format!("HEAD..{}", remote_ref),
                    "--oneline",
                    "-n",
                    "10",
                ],
            ) {
                report.incoming_commits = log_out
                    .lines()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect();
            }
        }

        report.update_available = report.commits_behind > 0;

        if let Some(ref err) = report.fetch_error {
            report.summary = format!(
                "Could not reach origin ({}); cached state shows {} commit(s) behind {}",
                err, report.commits_behind, remote_ref
            );
        } else if report.detached_head {
            report.summary = format!(
                "Detached HEAD ({} commit(s) behind {}); checkout a branch to update",
                report.commits_behind, remote_ref
            );
        } else if report.update_available {
            report.summary = format!(
                "Update available! {} new commit(s) on {}{}",
                report.commits_behind,
                remote_ref,
                if report.dirty_files_count > 0 {
                    format!(" ({} local uncommitted file(s))", report.dirty_files_count)
                } else {
                    String::new()
                }
            );
        } else if report.commits_ahead > 0 {
            report.summary = format!(
                "Up to date with {} ({} local commit(s) ahead{})",
                remote_ref,
                report.commits_ahead,
                if report.dirty_files_count > 0 {
                    format!(", {} uncommitted file(s)", report.dirty_files_count)
                } else {
                    String::new()
                }
            );
        } else {
            let short_sha = run_git(&repo, &["rev-parse", "--short", "HEAD"])
                .unwrap_or_else(|| "HEAD".to_string());
            report.summary = format!(
                "Up to date (v{}, {} on {}{})",
                report.current_version,
                short_sha,
                report.branch,
                if report.dirty_files_count > 0 {
                    format!(", {} uncommitted file(s)", report.dirty_files_count)
                } else {
                    String::new()
                }
            );
        }

        return report;
    }

    // Fallback: Query GitHub API via curl if no git checkout is present
    if fetch_remote {
        let user_agent = format!("PostureFlow/{}", APP_VERSION);
        if let Ok(out) = Command::new("curl")
            .args([
                "-fsSL",
                "--max-time",
                "4",
                "-H",
                &format!("User-Agent: {}", user_agent),
                "-H",
                "Accept: application/vnd.github+json",
                "https://api.github.com/repos/mzia/PostureFlow/commits/main",
            ])
            .output()
        {
            if out.status.success() {
                if let Ok(json) = serde_json::from_slice::<serde_json::Value>(&out.stdout) {
                    let sha = json
                        .get("sha")
                        .and_then(|v| v.as_str())
                        .map(|s| s.chars().take(7).collect::<String>());
                    let msg = json
                        .get("commit")
                        .and_then(|c| c.get("message"))
                        .and_then(|m| m.as_str())
                        .and_then(|m| m.lines().next())
                        .unwrap_or("Latest main commit");
                    if let Some(short_sha) = sha {
                        report.remote_commit = Some(format!("{} {}", short_sha, msg));
                        report.summary = format!(
                            "Installed v{} • Latest remote on main: {} ({})",
                            report.current_version, short_sha, msg
                        );
                        return report;
                    }
                }
            } else {
                report.fetch_error = Some("GitHub API request failed".to_string());
            }
        }
    }

    report.summary = format!(
        "PostureFlow v{} (No local git repository detected)",
        report.current_version
    );
    report
}

/// Fast-forwards the local git checkout from `origin/<branch>`, safely stashing and restoring
/// any uncommitted tracked modifications.
pub fn apply_self_update() -> Result<String, String> {
    let repo = locate_git_repo().ok_or_else(|| {
        "Could not locate local PostureFlow git repository. Clone https://github.com/mzia/PostureFlow or set POSTUREFLOW_REPO.".to_string()
    })?;

    let report = check_for_updates(true);
    if let Some(err) = report.fetch_error {
        return Err(format!("Failed to fetch from origin: {}", err));
    }
    if report.detached_head || !is_valid_branch_name(&report.branch) {
        return Err("Refusing to auto-update on a detached HEAD or invalid branch. Checkout a branch (e.g. 'git checkout main') first.".to_string());
    }
    if !report.update_available {
        return Ok(format!("Already up to date: {}", report.summary));
    }

    let remote_ref = format!("origin/{}", report.branch);

    // Record existing stash ref before attempting to stash so we only pop a stash we created
    let stash_before = run_git(&repo, &["rev-parse", "-q", "--verify", "refs/stash"]);
    let tracked_dirty = run_git(&repo, &["status", "--porcelain", "-uno"])
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false);

    let mut created_stash = false;
    if tracked_dirty {
        run_git_status(&repo, &["stash", "push", "-m", "postureflow-auto-update"])
            .map_err(|e| format!("Failed to stash local changes before update: {}", e))?;
        let stash_after = run_git(&repo, &["rev-parse", "-q", "--verify", "refs/stash"]);
        created_stash = stash_after.is_some() && stash_after != stash_before;
    }

    if let Err(err) = run_git_status(&repo, &["merge", "--ff-only", &remote_ref]) {
        if created_stash {
            let _ = run_git_status(&repo, &["stash", "pop"]);
        }
        return Err(format!(
            "Fast-forward merge from {} failed: {}",
            remote_ref, err
        ));
    }

    if created_stash {
        if let Err(err) = run_git_status(&repo, &["stash", "pop"]) {
            return Err(format!(
                "Fast-forwarded to {}, but 'git stash pop' reported conflicts ({}). Resolve manually in {}.",
                remote_ref,
                err,
                repo.display()
            ));
        }
    }

    let new_head = run_git(&repo, &["log", "-1", "--format=%h (%s)", "HEAD"])
        .unwrap_or_else(|| "latest".to_string());

    Ok(format!(
        "Successfully pulled {} new commit(s) from {} -> {}.\nRun './install.sh' in {} to rebuild and deploy updated binaries.",
        report.commits_behind,
        remote_ref,
        new_head,
        repo.display()
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_check_for_updates_local_only() {
        let rep = check_for_updates(false);
        assert_eq!(rep.current_version, APP_VERSION);
        assert!(!rep.summary.is_empty());
    }

    #[test]
    fn test_username_validation() {
        assert!(is_valid_username("mzia"));
        assert!(is_valid_username("alice_dev-1"));
        assert!(!is_valid_username(""));
        assert!(!is_valid_username("../root"));
        assert!(!is_valid_username("a/b"));
        assert!(!is_valid_username("user;id"));
    }

    #[test]
    fn test_branch_name_validation() {
        assert!(is_valid_branch_name("main"));
        assert!(is_valid_branch_name("feat/cross-machine-update"));
        assert!(!is_valid_branch_name("-evil-flag"));
        assert!(!is_valid_branch_name("a..b"));
        assert!(!is_valid_branch_name("branch with spaces"));
    }
}
