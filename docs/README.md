# Vane documentation

New to Vane? Start with the [project README](../README.md). These guides follow
`main`, so the latest release may be a little behind. For a visual tour, see the
website's [field guide](https://vane.so/docs.html).

<p align="center"><img src="https://vane.so/media/vane-varied-spaces-v1-1536.webp" alt="Vane with sidebar tabs and Spaces" width="760"></p>

```mermaid
flowchart LR
    You([You]) --> B[Everyday browsing]
    You --> F[Reading and customization]
    You --> D[Profiles, data, and privacy]
    You --> I[Extensions and integrations]
    B -.->|something broke| R[Recovery and compatibility]
    Dev([Contributor]) --> W[Development and releasing]
```

## Using Vane

| Guide | Covers |
| --- | --- |
| [Everyday browsing](BROWSING.md) | Tabs, folders, Spaces, windows, search, shortcuts, Library, downloads, and media. |
| [Reading and customization](FEATURES.md) | Reader, saved articles, Easels, capture, Boosts, Space templates, themes, and Battery Saver. |
| [Profiles, data, and privacy](DATA-AND-PRIVACY.md) | Passwords, passkeys, imports, exports, backups, website data, iCloud, and private browsing. |
| [Extensions and integrations](INTEGRATIONS.md) | Extensions, content blocking, site permissions, AI connections, and Live Folders. |
| [The `vane` command-line tool](CLI.md) | Let agents drive Vane from a terminal: tabs, page snapshots, clicks, typing and screenshots. |
| [Chrome features in a WebKit browser](CHROMIUM-GAPS.md) | What Vane adds that Chrome has, what it can't add and why, Widevine, and Act as Chrome. |
| [Privacy policy](../PRIVACY.md) | What Vane stores, what it sends, and how to control it. |

When something goes wrong:

- A page came back paused after a crash: [crash recovery](CRASH-RECOVERY.md).
- You're worried about losing form text: [draft protection](DRAFT-PROTECTION.md).
- A download stopped: [downloads](DOWNLOAD-RELIABILITY.md#behavior-and-limits).
- A site doesn't work: [site compatibility](REAL-SITE-COMPATIBILITY.md).
- A site wants Chrome, or a video won't play: [Chrome features](CHROMIUM-GAPS.md).

## Reference

Detailed records of how features behave, how they were tested, and where they stop.

| Topic | Document |
| --- | --- |
| Passwords and Keychain | [Password manager](PASSWORD-MANAGER.md) |
| Extensions | [Extension validation](EXTENSION-VALIDATION.md), [Manifest V2](MANIFEST-V2-COMPATIBILITY.md), [worker identity](EXTENSION-WORKER-IDENTITY.md) |
| Sites and streaming | [Site compatibility](REAL-SITE-COMPATIBILITY.md), [streaming](STREAMING-COMPATIBILITY.md) |
| Permissions | [Site permissions](SITE-PERMISSIONS.md) |
| iCloud | [Provisioning](ICLOUD-PROVISIONING.md), [validation](ICLOUD-VALIDATION.md) |
| Security | [Security review](SECURITY-AUDIT.md), [security policy](../SECURITY.md) |
| Recovery | [Crash recovery](CRASH-RECOVERY.md), [draft protection](DRAFT-PROTECTION.md), [downloads](DOWNLOAD-RELIABILITY.md) |
| Performance | [Startup](STARTUP-PERFORMANCE.md), [sidebar](SIDEBAR_PERFORMANCE.md), [UI responsiveness](UI-RESPONSIVENESS.md), [page scripts](PAGE-SCRIPT-PERFORMANCE.md), [CI](CI-PERFORMANCE.md) |

## Working on Vane

- [Contributing](../CONTRIBUTING.md): your first change and pull request.
- [Development](DEVELOPMENT.md): setup, CLI, tests, and project structure.
- [Releasing](RELEASING.md): versions, signing, notarization, and publishing.
- [Website](WEBSITE.md): the `website` branch, search, and shared-link previews.
- [App icons](../AppIcons/README.md).

Finished implementation plans, specs, and one-off investigations were removed from
the tree; they're still in the Git history.
