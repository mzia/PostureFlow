# Xcode Cloud Setup for PostureFlow (macOS)

PostureFlow uses a split CI/CD architecture:
- **GitHub Actions** (`.github/workflows/`): PR validation across Ubuntu/Linux (Rust + D-Bus + ShellCheck), macOS (`swift test`), Windows, Flatpak, and Snyk.
- **Xcode Cloud** (25 free compute hours/month with your Apple Developer membership): Managed Apple signing, entitlement & provisioning conformance checks, and **Developer ID Notarization** of `PostureFlow.app` + embedded System Extensions.

---

## 1. One-Time Local Setup (Generate `PostureFlow.xcodeproj`)

Xcode Cloud requires an `.xcodeproj` to discover the `PostureFlowApp` scheme and embedded System Extensions:

```bash
brew install xcodegen
cd macos
APPLE_TEAM_ID=YOURTEAMID xcodegen generate --spec project.yml
```

> **Tip:** Once generated, remove `macos/PostureFlow.xcodeproj/` from `.gitignore` and commit the project (or keep `project.yml` as the source of truth—[`macos/ci_scripts/ci_post_clone.sh`](ci_scripts/ci_post_clone.sh) automatically regenerates it on every Xcode Cloud run).

---

## 2. Configure Your Xcode Cloud Workflow

1. Open `macos/PostureFlow.xcodeproj` in Xcode.
2. Open **Product → Xcode Cloud → Create Workflow...** (or configure in App Store Connect → Xcode Cloud).
3. Connect the `mzia/PostureFlow` GitHub repository.
4. Set the **Scheme** to `PostureFlowApp` and add environment variable:
   - `APPLE_TEAM_ID` = `<your 10-character Apple Developer Team ID>`
5. Configure **Start Conditions**:
   - **Tag Changes** (`v*`) for release builds, or **Branch Changes** (`main`) for continuous conformance verification.
6. Configure **Actions**:
   - **Test** (`macOS` latest + optionally latest macOS beta): runs `PostureFlowSharedTests` and `PostureFlowHelperTests`.
   - **Archive** (`macOS`):
     - **Deployment Preparation**: select **Notarize (Developer ID)** *(required for `PostureFlowNetExtension` and future `PostureFlowESExtension`, since Endpoint Security is Developer ID-only and not Mac App Store)*.

---

## 3. What Xcode Cloud Verifies Automatically

- **Entitlement & Provisioning Conformance**: Validates `com.apple.developer.system-extension.install`, `com.apple.developer.networking.networkextension`, App Group (`group.io.github.mzia.postureflow`), and `com.apple.developer.endpoint-security.client` (once approved by Apple).
- **Hardened Runtime & Code Signing**: Verifies deep signing across `PostureFlow.app` and `Contents/Library/SystemExtensions/io.github.mzia.postureflow.net-extension.systemextension`.
- **Apple Notarization**: Submits the archive directly to Apple's Notary Service and produces a downloadable, notarized `PostureFlow.app` artifact without storing `.p12` certificates in GitHub Secrets.

> **Note:** Xcode Cloud runs on ephemeral macOS VMs and cannot interactively approve `OSSystemExtensionManager` or load live kernel extensions (`NEFilterDataProvider` / `EndpointSecurity`). Always run a final runtime smoke test of System Extension activation on a physical Mac or local macOS VM (`systemextensionsctl developer on`).
