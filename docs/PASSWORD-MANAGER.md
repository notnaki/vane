# Password manager

Vane stores passwords locally in the macOS login Keychain. Existing creator codes,
profile security domains and default HTTPS credential identities are unchanged. Edits
update the owned Keychain item in place; macOS can refresh its opaque reference when a
website or username changes. No vault, backend or cloud analysis is added. Syncing through
iCloud Keychain is [optional](DATA-AND-PRIVACY.md#icloud-sync) and off until you choose it.

## Sealed logins

Any program running as you can add a login-keychain item that carries Vane's creator code.
So every login Vane saves carries a seal in its Keychain comment: HMAC-SHA256 tags, under a
key only Vane can read, over the profile scope, website, account and password. An item
without a valid seal is never listed, offered in the chooser, filled, exported or synced;
it stays in Keychain Access and is never deleted. The key is a "Vane saved-login seal"
generic password in the login keychain, readable without a macOS prompt only by Vane
(the data-protection keychain is unavailable to builds without iCloud).

The first launch of this version seals every login Vane already holds in that data
directory, then turns the check on (trust on first use; a locked keychain or a cancelled
prompt retries at the next launch). Editing an item's comment in Keychain Access, or saving
with an older Vane after that, hides the item. If the seal key is deleted after the first
launch, no login verifies and no new key is made while one is left; removing
`passwordSealsStamped.v1` from Vane's defaults reseals the current items. With no login left,
as after macOS replaced the login keychain, Vane makes a new key at the next launch or iCloud
sync, and iCloud's copies come back. Logins of the old keychain stay hidden if it is added again.

## Fill a saved account

Focus a username or current-password field to show the native account chooser. Rows name
the account and matching HTTPS website, including a nondefault port. “No username” means
the saved item has an empty username; it does not mean the item is broken. Use Up/Down
and Return to choose, Escape to dismiss, or click a row. Nothing fills until an account
is chosen, even when only one matches: a form appearing on a page is not a request to sign
in. An account picked on the main page's username-only form carries into the next
same-origin password page for up to two minutes. A hidden or read-only account identity
must match that choice. An explicit account choice can fill an `off` form. Filling never
submits.

Events a page dispatches from script (`dispatchEvent`, `click()`) do not open the chooser.
A focus opens it only while the page holds the keyboard, meaning its web view is first
responder in the key window: WebKit reports a script's `element.focus()` as a trusted
focus wherever the keyboard is, so a focus alone proves nothing. WebKit would also make
the web view first responder for that script focus; while another control holds the
keyboard Vane refuses that, so a page cannot pull typing out of Find or the command bar.
Up/Down and Return reach a focus-opened list only while the page holds the keyboard.
Typed in Find, the command bar or any other native field, they close the list and go
where they were typed. Clicking a row is unaffected. A list opened by focusing a field
also fills only while the focus is still in that login: the fill asks the document for its active element (through open shadow roots
and same-origin frames) before the username and again before the password, so a page that
hides the blur and moves focus elsewhere gets nothing from Return. The **Fill Password**
menu command and a continued sign-in do not depend on focus.

One case remains open. A page whose own text field already has the keyboard, or one that
focuses a field while no control holds the keyboard, can call `focus()` on its login field
just before a Return it expects, such as the end of a search. The same applies when
closing Find or the command bar hands the keyboard back to a page that was focusing its
login; a held, auto-repeating Return never chooses from such a list, only a fresh press does.
That Return chooses the first account. The list is drawn before the key can reach it, and
the password fill asks for Touch ID unless a prompt was answered in the last five minutes;
nothing else stands in the way.

Filling a password asks macOS for device-owner authentication first — Touch ID, an Apple
Watch, or the login password. One successful prompt covers every tab for five minutes;
locking the screen, display or system sleep and fast user switching end that window at once. Only one prompt
is on screen at a time: fills that arrive while it is up wait for its answer, and a prompt
whose last fill was cancelled is dismissed. A username-only
step asks nobody and reads no secret from the Keychain. If the prompt is cancelled or
fails, nothing fills and the chooser stays closed. A navigation while
the prompt is up cancels the fill and dismisses the prompt. The page, address, document
and origin are rechecked after any prompt, before the secret is read. **Settings → Profiles → Passwords → Require Touch ID to fill passwords** is on by default
and applies to the whole app; turning it off asks for the same authentication.

Detection prefers `autocomplete=username`, `current-password`, and `new-password`, then
conservative field names and email fields. In a form where nothing is named like an
account, the text field before the password is taken for it, as a guess: what is already
typed there stays when a login fills. New fields and visibility/type changes are
rediscovered after a short coalesced delay. Username-first flows retain an account only
within the same form replacement or one same-origin navigation, for up to two minutes.
A first step with no form counts too, by Enter or a button labelled next, continue or sign in.
The account remains attached to that password step for capture after submission.

Visible controls in nested **open** shadow roots use the same chooser, fill, generation
and submission-review path. Focus follows open roots and same-origin frames; input/change
events cross open shadow boundaries so component state can update. Hidden, inert,
`aria-hidden` and clipped hosts or slots do not grant access to their controls. Roots and
fields inserted later are observed, with a paced one-second scan for roots attached to
an existing host; focusing a new root admits its listeners immediately. Discovery stops
on page exit, resumes on page-cache restore and removes listeners from detached roots. A traversal
budget (20,000 elements, 128 tree scopes, 32 shadow levels per scan) refuses incomplete
scans. Closed shadow-root controls remain inaccessible.

Controls linked to an external native form with `form=` must also pass the action
checks of every composed ancestor form, including forms reached through slots.
These checks repeat after username events and before each generated-password field
write; the same boundary applies to submission capture.

A retained separate username form can also identify a later password-only form when the
password's sole `aria-labelledby` reference uniquely names that previously chosen
`autocomplete=username` input in the same document/tree scope. The input must retain
its chosen value, become hidden or read-only, and remain within safe form actions. This
association lasts up to two minutes, constrains the account, and participates in the
chooser's field identity; replacing it or removing the reference invalidates the old
chooser. Unrelated text, duplicate IDs and references across shadow roots or frames do
not establish an account association. The browser still requires account selection and
never submits or treats a submission as verified authentication.

Saved credentials never fill new-password fields. The one exception is a sign-in form that
marks its only password that way to stop autofill: when the form's id, name or action path
says it signs in, and neither the form nor the field speaks of a new password, it is treated
as a sign-in. In any such form, a lone text field before the password is the account name. Multiple unlabelled passwords are
ambiguous and are not guessed at. Hidden, offscreen, clipped, disabled, read-only and
one-time-code fields are excluded from writing. A hidden/read-only username can be an
identity hint, but is never written. Form actions and submit-button overrides must stay
on the same HTTPS origin. Scheme, host and port must match; HTTP downgrades and certificate
exceptions do not grant password access. Same-origin embedded forms require explicit
frame focus. Opaque sandbox, plaintext and detached/hidden frames are refused.

A login inside a cross-origin HTTPS iframe (for example App Store Connect's Apple ID
sign-in from idmsa.apple.com) belongs to the iframe's site, not the page around it: it
is offered, saved and filled for the iframe's origin, and the save card names that site
and the page it was signed in through. The page can never read or fill that login in
its own fields, and a chosen account fills only the frame whose field opened the list.
WebKit's frame information decides the origin, never the page's script. The top page
must itself be a trusted HTTPS page, and a frame whose host and port has any
certificate exception in the profile (remembered, private, or let through in any tab)
gets nothing. Another frame's dismiss messages cannot close a frame's list or cancel its fill waiting
on Touch ID (moving focus into another frame still closes the list, as any blur does). The top page's script reads no
cross-frame message until the app arms it for one placement; the page itself can see
that placement message, which only tells it where its own iframe sits. Account continuation
across a username page and password generation remain main-frame only.

Every fill targets document and field identities in an isolated WebKit content world.
The app rechecks the web view, document generation and origin around asynchronous work;
the script checks the live fields again between username/password input events.

## Generate a new password

Focus a field marked as a new password, or clearly named as new/confirmation, to show
Generate password. Set 12–64 characters and choose lowercase, uppercase, numbers and
symbols. Use generated password fills the new field and its recognized confirmation,
without changing the current password or submitting. Site maximum lengths are respected:
if a field rejects the length or changes during filling, refocus it and try again.
Unlabelled pairs may require manual entry. Add/edit/review forms have the same generator.
Generated values use the platform secure random source and are stored only after consent.

## Review a submitted password

In **Settings → Profiles → Passwords**, **Offer to save passwords** controls browser save/update
offers for the selected profile and defaults to on. Turn it off when using an extension
password manager. Pending offers are dismissed and submission lookups cannot create new
offers or save credentials while it is off. Existing saved-password autofill, manual
Settings edits and password imports remain available.

A form submission can produce an unverified save/update offer. Click Review to correct
the HTTPS website, username and password, then explicitly Save or Update. Return while
typing in the page does not accept an offer. Submission is not proof that authentication
succeeded; the offer says so. Visible `aria-invalid` credentials or an alert inside the
submitted form (unless marked as a success) retract that attempt. Repeated unchanged submissions produce one offer.
A password scrolled out of sight by the time its button is pressed still counts. When the
page a sign-in leads to asks for the password again, the offer to replace the saved one goes.
A fetch-based form is captured on page exit only after a recent trusted submit-control
activation or Enter in a credential field. A script-driven sign-in with no form (a
type=button or role=button control, or a link that runs a script and says it signs in) is
captured by a trusted press of a control after a filled password, or Enter in it, and
offered only if the page hides within 10 seconds or
the password field goes away (within 30 seconds) with no other password left on screen.
Where that page goes straight on to another site within the same 30 seconds, Vane has held
the login in memory since the press and offers it there; typing again, or another button,
drops it, and so does a button for another account ("Continue with Google").
Show/hide toggles (`aria-pressed`, or labelled show, hide, reveal), Cancel, Close, Back,
"forgot", "reset" and "use SMS instead" controls, controls before the password and
unlabelled controls inside the field's own wrapper never capture; one labelled sign in,
log in, continue or next there (a password step's arrow) still does. Simply leaving a filled
form does not save it.

New accounts never silently replace existing accounts. Correcting a draft onto an existing
account, or finding a changed Keychain revision, requires another explicit update review.
Keychain errors retain the draft and offer recovery guidance. Unanswered offers expire
after five minutes and disappear when navigating to another origin or releasing the page.
An offer does follow the sign-in itself to another origin, for two minutes after the password
was sent: through the form's redirects, a code asked for in between, and pages it lands on
that send themselves on within ten seconds. A link you click ends it. The offer is
always for the site the password was typed on, which the card names. When a sign-in pop-up
closes itself, its offer moves to the page that opened it.
Never suppresses future offers for the originating hostname in that profile. Reverse it
with Allow saving under Never Saved in Settings → Profiles → Passwords.

## Manage and protect credentials

**Require Touch ID to view passwords** (on by default, for every profile) locks Settings →
Profiles → Passwords. Like a locked folder, the locked pane holds the inline Touch ID control
and starts listening as soon as the page is in front, so a touch of the sensor opens the list
with no system sheet. It starts on its own once per presentation: after a cancel or failure,
tap the control to try again. **Use Password…** opens the macOS sheet with the login-password
fallback. The Locked Folders unlock method in Settings → Profiles → Privacy and Security applies here
too: **System**, or a Mac without Touch ID, uses the macOS sheet instead of the inline
control. Leaving the pane takes a waiting scan down. The list locks again after
five minutes without a key press, click or scroll in its window, and when you leave the page,
the screen locks, the display or the Mac sleeps, the session switches or another profile is
selected. Turning the setting on while the list is open keeps it open. Locking also dismisses
a Touch ID sheet still on screen. Reveal,
copy and edit still authenticate on their own. A screen lock, display
or system sleep and a session switch also hide a revealed password at once and drop an open
edit or a half-filled Add password form, even with the setting off; the page's save card
hides its password too.

Settings → Profiles → Passwords searches website/account names and sorts by website, username or
recent use. The ⓘ beside the heading explains iCloud sync and passkeys; Import passwords…
is in the ⋯ menu beside Add password. Open a website for each account’s origin, username and
password as label-left rows with copy, reveal, edit and delete. Repeated usernames for
different origins are explained. Refresh passwords retries failed reads; locked, denied and
missing Keychain items are distinguished. Renaming or changing a website cannot overwrite
an existing account. Imported HTTP items remain manageable at their original origin but
cannot be autofilled. The folder unlock method moved to Settings → Profiles → Privacy and Security →
Locked Folders.

Delete removes the row at once and shows “Deleted <account> · <website>” with Undo for five
seconds; ⌘Z undoes it too unless a text field is being edited, and VoiceOver announces the
shortcut. The toast stays while it has VoiceOver or keyboard focus. The Keychain item is
deleted when the toast expires, or straight away when you leave the page, the pane locks,
the profile changes, passwords are imported or Vane quits. Undo writes nothing. An
item already missing from the Keychain counts as deleted, and saving the same login again
later lists it again. A delete that fails puts the row back with an error; one
failing at any point during quit stops the quit with the usual “Changes couldn’t be saved”
alert.

Hidden passwords are always eight bullets. Revealed passwords are monospaced, with digits
blue and symbols pink so l/1/I and O/0 are distinguishable; VoiceOver reads the plain value.

Reveal, password copy, edit and the existing export flow use macOS device-owner
authentication, including its login-password fallback when Touch ID is unavailable.
Autofill uses the same authentication with a five-minute window (see above).
Custom data directories no longer bypass authentication. Reveals hide after 60 seconds;
leaving the page clears temporary secrets and invalidates pending
authentication. Draft/save-offer reveals also hide automatically. Copy password buttons mark clipboard items concealed for cooperating clipboard managers and expire after 60 seconds only if
the clipboard has not changed, even if later copied text is identical. This cannot control
clipboard utilities that ignore the concealed marker.

Profiles and disposable data-directory namespaces remain separate. Private windows do
not read, fill, generate through the saved-password bridge, or persist password offers.
Existing import/export remains available; this change adds no export format or new
plaintext-export action. No strength or reused-password analysis is added.

Passkeys are WebKit's own: Apple approved Vane's managed browser passkey entitlement
(2026-10-06), and builds signed with the provisioning profile that carries it (releases from
0.2.4) hand WebAuthn requests to the macOS passkey sheet. Ad-hoc and unprovisioned builds lack
it, and Settings says so. Vane does not store or simulate passkeys itself. A page's
background request for username-field suggestions (`mediation: 'conditional'`) stays pending
without reaching WebKit: its Mac web view cannot show those suggestions, and with several web
views in one window the request could block the passkey sheet (`PasskeyRequests.swift`).

## Apple Passwords and iCloud Keychain

Vane cannot fill or save passwords held in Apple Passwords (iCloud Keychain). To use
them, export a CSV from the Passwords app’s File menu, then choose
**Vane → Passwords → Import Passwords…** (or **Import passwords…** in Settings →
Profiles → Passwords), then delete the CSV. The copy is local and
does not follow later changes on your other devices.

Apple’s **iCloud Passwords** extension does not work in Vane. It only relays messages to
Apple’s helper (`PasswordManagerBrowserExtensionHelper`, native-messaging host
`com.apple.passwordmanager`), and macOS refuses to start that helper for any parent
process outside Apple’s list. Vane does not run native-messaging hosts for any
extension. No public API for reading Passwords items for arbitrary websites was found, and
in a probe on macOS 27.0.1 the system **Edit → AutoFill → Passwords…** command stayed
disabled for web page fields. Evidence
and the path that could enable this are in
[Extension validation](EXTENSION-VALIDATION.md#icloud-passwords-investigation--2026-11-22).

## Validation boundaries

`swift test --filter Password` covers real WebKit fixtures for dynamic forms, username-first
flows, signup/change fields, account choice, rejected attempts, form abandonment,
navigation/field races, frame/origin/action boundaries, profiles/private mode, generator
options, Keychain errors/collisions, manager sorting, clipboard ownership, popup rendering,
keyboard scrolling, script-dispatched focus/click, page `focus()` and list keys while a
native field holds the keyboard, fill-time focus, and the autofill authentication gate
(prompt, refusal, five-minute window, lock/sleep, navigation during the prompt, fills
sharing one prompt, dismissal of a prompt nobody waits for). Those gate cases stub the
authenticator and the Keychain reader, in a never-shown window that reports itself key; no
test raises a system prompt, and under XCTest the unstubbed gate refuses instead of prompting. Set `VANE_TEST_KEYCHAIN=1` for the isolated import/export round trip.
Keychain-dependent tests skip explicitly if the host cannot store disposable items.
`VANE_PASSWORD_SNAPSHOTS=/tmp/vane-password-ui` writes native fixture PNGs, including the
manager's list, locked (listening, after a cancel, and the macOS-sheet method), detail,
undo-toast and add-sheet states in light and dark
(`PasswordManagerSnapshotTests`, a names-only fixture list and a stubbed lock). Tests never
show a real Touch ID prompt: `TestEnvironment.prepare()` installs a denying
`Passwords.authenticator` (debug builds only, so release builds cannot reach it) that also
answers the pane's inline scan, and `PasswordPaneLockTests` inject their own. The embedded
Touch ID view draws nothing offscreen, so the listening snapshot shows an empty space where
the fingerprint appears in the app.

`python3 scripts/check-browser-smoke.py --binary .build/debug/vane` assembles an ad-hoc
signed sandbox fixture. It also writes disposable credentials, exits, reads them from a
fresh process of the same signed app, verifies profile/port isolation, and deletes them.
The runner tracks bundle paths, PIDs and start times and verifies process exits.

For focus-free local validation without Keychain access or native presentation, run:

```sh
python3 scripts/run-native-tests.py --jobs 2 --filter 'PasswordShadowAutofillTests|PasswordOriginTests|PasswordGeneratorTests|PasswordServiceReviewTests|PasswordIntegrationBoundaryTests'
```

The shadow fixtures use nonpersistent real WebKit documents and attached, never-ordered
windows. They cover nested/dynamic roots, composed focus/events, local submission capture,
explicit retained-username association, stale replacements, host/slot visibility,
action/formaction policy, focused same-origin and opaque-frame boundaries, generation,
rejected attempts and lifecycle teardown. Native chooser interactions, keyboard routing,
profile/private bridge behavior and navigation-continuation integration still require the
existing foreground suites in required CI; focus-free fixtures do not prove those UI checks.

These are controlled fixtures, not verified provider sign-ins. Unusual SPA login-completion
signals, closed shadow roots, sign-in frames inside another site's
frame (no list and no fill; saving still works) and nonstandard fetch buttons can require manual entry or adding a login in Settings. Visible rejection markers
are heuristics and cannot establish authentication success. The autofill requirement is a
preference: someone who can already edit the app's preferences outside Vane can turn it
off, and a Mac that cannot evaluate device-owner authentication cannot fill while it is on.
Touch ID/VoiceOver behavior,
Developer ID upgrades, notarized clean-Mac persistence, and broad real-site compatibility
need separate device/user validation. The existing import/export and isolated signed
persistence checks do not establish those claims.
