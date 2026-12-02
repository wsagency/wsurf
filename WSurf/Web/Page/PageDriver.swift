// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation
import WebKit

@MainActor
enum PageDriver {
    @TaskLocal static var refusesFilledSecrets = false
    @TaskLocal static var includesDocumentURL = true
    @TaskLocal static var allowsAgentWindowCapture: (@MainActor @Sendable () -> Bool)?
    static let filledSecretRefusal = "The page contains a protected password or sensitive field."

    // MARK: - The page-side runtime

    static func scripted(_ body: String) -> String {
        "(() => {\n" + prelude + body + "\n})()"
    }

    /// `scripted` for `callAsyncJavaScript`, whose body is already a function body that may `await`.
    static func scriptedAsync(_ body: String) -> String {
        prelude + body
    }

    private static var prelude: String {
        let frameCheck: String
        if let frame = selectedFrame {
            if frame.frame.webKit != nil, let id = jsonString(frame.frame.documentID) {
                frameCheck = "if (globalThis.__wsurfNativeFrameNonce !== \(id)) return JSON.stringify({ stale: true });\n"
            } else if let id = jsonString(frame.frame.documentID) {
                frameCheck = "if (window.__wsurfFrameDocumentID !== \(id)) return JSON.stringify({ stale: true });\n"
            } else {
                frameCheck = ""
            }
        } else {
            frameCheck = ""
        }
        let secretCheck = refusesFilledSecrets
            ? "if (R.hasFilledSensitiveField()) return JSON.stringify({error: '\(filledSecretRefusal)'});\n"
            : ""
        return PageAutomationGuard.scriptCheck + PageRuntime.script + "\n" + frameCheck + secretCheck
    }

    // MARK: - Reading

    static func readRenderedPage(
        _ webView: BrowserPage,
        lookingFor: String = "",
        maxTextLength: Int = 2400,
        controlLimit: Int = 40,
        textOffset: Int = 0,
        controlOffset: Int = 0,
        scope: String = "",
        viewportOnly: Bool = false
    ) async -> String {
        await PageSettle.untilIdle(webView)
        await PageSettle.untilQuiet(webView)
        return await snapshot(
            webView, lookingFor: lookingFor, textLimit: maxTextLength,
            controlLimit: controlLimit, textOffset: textOffset, controlOffset: controlOffset,
            scope: scope, viewportOnly: viewportOnly)
    }

    static func snapshot(
        _ webView: BrowserPage, lookingFor: String = "", textLimit: Int? = nil, controlLimit: Int? = nil,
        textOffset: Int = 0, controlOffset: Int = 0, scope: String = "", viewportOnly: Bool = false
    ) async -> String {
        let textLength = max(0, min(textLimit ?? outputBudget.textCharacters, outputBudget.textCharacters))
        let count = max(1, min(controlLimit ?? outputBudget.controls, outputBudget.controls))
        // Every caller of readPage reaches the page through here, so the scope bound is enforced once, before any script runs.
        if !scope.isEmpty {
            switch PageRuntime.validate(selector: scope) {
            case .success:
                break
            case .failure(.invalid):
                return "Invalid scope selector."
            case .failure(.empty), .failure(.tooLong):
                return "The scope selector must be 1 to \(PageRuntime.maxSelectorBytes) UTF-8 bytes."
            }
        }
        guard let query = jsonString(lookingFor), let selector = jsonString(scope) else { return "Invalid page query." }
        // The in-app assistant is shown what the page lists. A connection keeps refs of earlier observations, so it
        // acknowledges only the controls that fit the reply.
        let script = scripted(
            "return JSON.stringify(R.observe(\(query), \(textLength), \(count), \(max(0, textOffset)), \(max(0, controlOffset)), \(selector), \(viewportOnly), \(!accumulatesRefs)));"
        )
        guard let object = await evaluateJSON(script, in: webView) else {
            return "The page did not respond. Use readPage after it finishes loading."
        }
        if let error = object["error"] as? String { return error }
        guard let id = object["snapshot"] as? String, let documentID = object["document"] as? String,
            let url = object["url"] as? String
        else { return "The page changed. Use readPage again." }
        let controls = object["controls"] as? [[String: Any]] ?? []
        let available = max(300, outputBudget.totalCharacters - 650)
        let text = PageOutputBudget.prefix(object["text"] as? String ?? "", fitting: min(textLength, available / 2))
        var result = "PAGE TEXT:\n\(text)\n\nCONTROLS:\n"
        var refs = Set<Int>()
        var seen: [(ref: Int, hash: Int)] = []
        for control in controls {
            var row = renderControl(control)
            guard !row.isEmpty, let ref = control["r"] as? Int else { continue }
            if refs.isEmpty && PageOutputBudget.cost(result + row) > available {
                var summary = control
                summary["h"] = nil
                summary["o"] = nil
                row = renderControl(summary)
            }
            guard PageOutputBudget.cost(result + row + "\n") <= available else { break }
            result += row + "\n"
            refs.insert(ref)
            if let hash = control["sg"] as? Int {
                seen.append((ref, hash))
            }
        }
        await acknowledge(seen, in: webView)
        let totalText = object["textTotal"] as? Int ?? 0
        let start = object["textStart"] as? Int ?? 0
        let nextText = start + text.utf16.count
        let totalControls = object["controlTotal"] as? Int ?? 0
        let nextControl = (object["controlStart"] as? Int ?? 0) + refs.count
        if includesDocumentURL, PageOutputBudget.cost(url) <= 350 {
            result += "\nurl: \(url)"
        }
        result += "\nobservationID: \(id)"
        if let reset = object["controlReset"] as? String, !reset.isEmpty {
            result += reset == "query_changed"
                ? "\nControl pagination restarted at 0 because the query or filters changed."
                : "\nControl pagination restarted at 0 because the offset exceeds the available controls. Offsets are list positions, not [ref] numbers."
        }
        if nextText < totalText {
            result += "\nMore text: readPage textOffset=\(nextText) (\(totalText) UTF-16 units total)."
        }
        if nextControl < totalControls {
            result += "\nMore controls: readPage controlOffset=\(nextControl) (\(totalControls) total); keep the same query and scope."
        }
        guard PageAutomationGuard.allowsExecution else { return staleMessage }
        observations.setObject(PageObservation(id: id, documentID: documentID, url: url, refs: delivered(refs, in: documentID, of: webView)), forKey: webView)
        return result
    }

    /// `refs` plus, for a connection that keeps refs across observations, those already delivered for the same document.
    static func delivered(_ refs: Set<Int>, in documentID: String, of webView: BrowserPage) -> Set<Int> {
        guard accumulatesRefs, let prior = observation(in: webView), prior.documentID == documentID else { return refs }
        return prior.refs.union(refs)
    }

    nonisolated struct ListedLink: Equatable, Sendable {
        let label: String
        let url: URL
    }

    nonisolated static let linkArrow = " \u{2192} "

    nonisolated static func listedLinks(in observation: String) -> [ListedLink] {
        var seen = Set<URL>()
        return observation.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("["),
                let arrow = line.range(of: linkArrow, options: .backwards)
            else { return nil }

            let head = line[..<arrow.lowerBound]
            guard let marker = head.range(of: "] link \""), head.hasSuffix("\"") else { return nil }
            let label = String(head[marker.upperBound..<head.index(before: head.endIndex)])

            var href = line[arrow.upperBound...]
            if let suffix = href.range(of: " (disabled)", options: .backwards),
                suffix.upperBound == href.endIndex {
                href = href[..<suffix.lowerBound]
            }
            guard let url = URL(string: String(href)),
                url.scheme == "https" || url.scheme == "http",
                seen.insert(url).inserted
            else { return nil }

            return ListedLink(label: label, url: url)
        }
    }

    static func renderControls(_ controls: [[String: Any]], limit: Int = 40) -> String {
        let lines = controls.prefix(limit).map(renderControl).filter { !$0.isEmpty }
        return "CONTROLS:\n" + lines.joined(separator: "\n")
    }

    static func renderControl(_ control: [String: Any]) -> String {
        guard let ref = control["r"] as? Int, let kind = control["k"] as? String else { return "" }
        let label = control["l"] as? String ?? ""
        var line = "[\(ref)] \(kind) \"\(label)\""
        switch kind {
        case "link":
            if let href = control["h"] as? String, !href.isEmpty {
                line += linkArrow + href
            }
        case "field":
            if control["s"] as? Int == 1 {
                if let type = control["t"] as? String, type != "text" {
                    line += " (\(type), sensitive)"
                } else {
                    line += " (sensitive)"
                }
                line += (control["f"] as? Int == 1) ? " = (filled, hidden)" : " = (empty)"
            } else {
                if let type = control["t"] as? String, type != "text" {
                    line += " (\(type))"
                }
                if let value = control["v"] as? String {
                    line += " = \"\(value)\""
                }
            }
        case "select":
            if control["s"] as? Int == 1 {
                line += (control["f"] as? Int == 1) ? " = (filled, hidden)" : " = (empty)"
            } else if let value = control["v"] as? String, !value.isEmpty {
                line += " = \"\(value)\""
            }
            if let options = control["o"] as? [String], !options.isEmpty {
                line += " (options: \(options.joined(separator: " | ")))"
                if let total = control["oc"] as? Int, total > options.count {
                    line += " (\(total) options; inspectControl for more)"
                }
            }
        case "checkbox", "radio":
            line += (control["c"] as? Int == 1) ? " (checked)" : " (unchecked)"
        default:
            break
        }
        if control["d"] as? Int == 1 {
            line += " (disabled)"
        }
        if control["ro"] as? Int == 1 {
            line += " (read-only)"
        }
        return line
    }

    // MARK: - Actions

    static func click(
        ref: Int, label: String, in webView: BrowserPage, announced: Bool = false, refreshControls: Bool = true
    ) async -> String {
        let resolved = await resolve(ref: ref, label: label, kinds: #"["button","link","checkbox","radio","field","select","combobox"]"#, in: webView)
        switch resolved {
        case .failure(let message):
            return message
        case .success(let found):
            if let category = SensitiveAction.category(of: found.label, context: found.context) {
                let permitted = await AgentActionConsent.permit(
                    label: found.label,
                    category: category,
                    host: (selectedFrame?.url ?? webView.url)?.host(),
                    authoredByAI: AgentAuthoredText.isPresent(in: webView),
                    policy: webView.context.actionPolicy
                )
                guard permitted else {
                    return SensitiveAction.declined(found.label, category: category)
                }
                guard PageAutomationGuard.allowsExecution else { return Self.staleMessage }
                if category == .publication {
                    AgentAuthoredText.clear(in: webView)
                }
            }
            if found.disabled {
                return "“\(found.label)” is disabled right now - the page isn't accepting it. Something else may need doing first."
            }
            await announce(ref: found.ref, in: webView, pause: announced)
            if let error = await prepareAction(ref: found.ref, in: webView) {
                return error
            }
            let suggestionScript = scripted("""
                   const el = window.__wsurfRefs[\(found.ref) - 1];
                   if (!el?.isConnected || !R.matchesRef(\(found.ref))) return JSON.stringify({ stale: true });
                   if (el.ownerDocument !== document) return JSON.stringify({ notSuggestion: true });
                   const active = el.ownerDocument.activeElement;
                   const typed = active?.matches('input:not([readonly]), textarea') ? R.norm(active.value).toLowerCase() : '';
                   const label = R.norm(R.labelOf(el, R.kindOf(el))).toLowerCase();
                   const option = el.getAttribute('role') === 'option';
                   if (!option && (R.kindOf(el) !== 'button' || typed.length < 2 || !label.startsWith(typed))) {
                     return JSON.stringify({ notSuggestion: true });
                   }
                   const error = R.actionable(el);
                   if (error) return JSON.stringify({ error });
                   const rect = el.getBoundingClientRect();
                   return JSON.stringify({ x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 });
                   """)
            // A parked page cannot take the native click (it would move the person's focus), so it gets the DOM click below
            // without asking the page about suggestions first.
            let suggestion = selectedFrame == nil && !webView.isParked ? await evaluateJSON(suggestionScript, in: webView) : nil
            if suggestion?["x"] is Double, suggestion?["y"] is Double {
                guard let capture = try? await computerFrame(in: webView) else {
                    return "Could not inspect “\(found.label)” on the visible page. Capture a new screenshot before trying again."
                }
                let currentSuggestion = await evaluateJSON(suggestionScript, in: webView)
                guard let x = currentSuggestion?["x"] as? Double, let y = currentSuggestion?["y"] as? Double else {
                    return staleMessage
                }
                let frame = capture.0
                let action: OpenAIJSON = [
                    "type": "click", "button": "left",
                    "x": .number(x * Double(webView.pageZoom) * Double(frame.pixels.width / frame.geometry.width)),
                    "y": .number(y * Double(webView.pageZoom) * Double(frame.pixels.height / frame.geometry.height)),
                ]
                do {
                    try await computerAction(action, frame: frame, in: webView)
                } catch PageComputerFailure.unverified {
                    // The event may have reached the page even when its receipt was missed.
                } catch {
                    return "Could not click “\(found.label)” on the visible page. Capture a new screenshot and try again."
                }
                let deadline = ContinuousClock.now + .seconds(2)
                repeat {
                    let state = await evaluateJSON(scripted("""
                        const el = window.__wsurfRefs[\(found.ref) - 1];
                        return JSON.stringify({ dismissed: !el?.isConnected || !R.visible(el)
                          || el.getAttribute('aria-selected') === 'true' });
                        """), in: webView)
                    if state?["dismissed"] as? Bool == true || webView.isLoading {
                        return "Clicked “\(found.label)”. \(await settleAndSnippet(webView))"
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                } while ContinuousClock.now < deadline
                return "Selection of “\(found.label)” was not confirmed. Read the current page before trying another option."
            }
            let script = scripted(
                """
                  const el = window.__wsurfRefs[\(found.ref) - 1];
                  if (!el || !el.isConnected) { return JSON.stringify({ stale: true }); }
                  const error = R.actionable(el);
                  if (error) return JSON.stringify({ error });
                  const kind = R.kindOf(el);
                  if (kind === 'checkbox' || kind === 'radio') {
                    if (R.isSensitiveSecret(el)) return JSON.stringify({ error: 'The user must fill this sensitive field. Do not retry with another tool.' });
                    if (el.readOnly || el.getAttribute('aria-readonly') === 'true') return JSON.stringify({ error: 'This control is read-only.' });
                  }
                  el.click();
                  return JSON.stringify({ ok: true });
                """)
            guard let object = await evaluateAction(script, fallback: ["ok": true], in: webView) else { return staleMessage }
            if let error = object["error"] as? String { return error }
            guard object["ok"] as? Bool == true else { return staleMessage }
            return "Clicked “\(found.label)”. " + (refreshControls ? await settleAndSnippet(webView) : "")
        }
    }

    /// - Parameters:
    ///   - allowSensitive: Types into a password, code or card field instead of refusing it. Only the Developer tier of an MCP
    ///     connection sets it, for a test secret that connection registered with its `MCPSecretScrubber`. The page is not
    ///     focused (so autofill never offers the vault), the field's frame must be the page itself, the value is not kept in
    ///     the page-side runtime, and the reply says a secret was typed without repeating it.
    ///   - secretWritten: Told what the secret came to once it was written: what the field holds now (a page may reformat a card
    ///     number), and whether the field is a password, code or card field. The caller hides the stored form too, and only
    ///     treats the value as a secret in the user's own records when the field really is one.
    static func type(
        text: String,
        intoField fieldLabel: String,
        ref: Int,
        submit: Bool,
        allowSensitive: Bool = false,
        secretWritten: ((SecretWrite) -> Void)? = nil,
        in webView: BrowserPage,
        announced: Bool = false,
        refreshControls: Bool = true
    ) async -> String {
        guard let encodedText = jsonString(text) else { return "Could not encode the input." }
        guard !allowSensitive || selectedFrame == nil else { return Self.secretInFrameMessage }
        let resolved = await resolve(ref: ref, label: fieldLabel, kinds: #"["field"]"#, in: webView)
        switch resolved {
        case .failure(let message):
            return message
        case .success(let found):
            if submit, let category = SensitiveAction.category(of: found.label, context: found.context) {
                let permitted = await AgentActionConsent.permit(
                    label: found.label,
                    category: category,
                    host: (selectedFrame?.url ?? webView.url)?.host(),
                    authoredByAI: true,
                    policy: webView.context.actionPolicy
                )
                guard permitted else {
                    return SensitiveAction.declined(found.label, category: category)
                }
            }
            await announce(ref: found.ref, in: webView, pause: announced)
            if let error = await prepareAction(ref: found.ref, in: webView) {
                return error
            }
            let script = scripted(
                """
                  const el = window.__wsurfRefs[\(found.ref) - 1];
                  if (!el || !el.isConnected) { return JSON.stringify({ stale: true }); }
                  \(allowSensitive ? Self.secretFieldGuard : "if (R.isSensitiveSecret(el)) { return JSON.stringify({ refused: true }); }")
                  if (R.disabled(el) || el.readOnly || el.getAttribute('aria-readonly') === 'true') { return JSON.stringify({ unavailable: true }); }
                  if (!['INPUT','TEXTAREA'].includes(el.tagName) && !el.isContentEditable) return JSON.stringify({ error: 'This control is not directly editable. Use click or keyboard controls.' });
                  if (el.tagName === 'INPUT' && ['file','hidden','checkbox','radio','button','submit'].includes(el.type)) {
                    return JSON.stringify({ error: el.type === 'file' ? 'Use chooseFilesOnPage; file selection requires the user.'
                      : 'Use fillFields or setChecked for checkbox and radio controls; this input cannot accept text.' });
                  }
                  let value = \(encodedText);
                  if (el.type === 'color') {
                    if (!/^#[0-9a-f]{6}$/i.test(value)) return JSON.stringify({ error: 'Use a color in #RRGGBB format.' });
                    value = value.toLowerCase();
                  }
                  if (el.type === 'date') {
                    const probe = el.cloneNode(false);
                    probe.value = value;
                    if ((value && !probe.value) || !probe.validity.valid) {
                      return JSON.stringify({ error: 'Use a valid date within the control min, max, and step constraints. Inspect the control before retrying.' });
                    }
                    value = probe.value;
                  }
                  if (el.type === 'range') {
                    const probe = el.cloneNode(false);
                    probe.value = value;
                    if (!value.trim() || !Number.isFinite(Number(value)) || Number(probe.value) !== Number(value) || !probe.validity.valid) {
                      return JSON.stringify({ error: 'Use a numeric value within the range min, max, and step constraints. Inspect the control before retrying.' });
                    }
                    value = probe.value;
                  }
                  const error = R.actionable(el);
                  if (error) return JSON.stringify({ error });
                  el.scrollIntoView({ block: 'center' });
                  if (\(refreshControls && !allowSensitive)) el.focus();
                  \(allowSensitive ? "" : "R.expectValue(el, value);")
                  R.setValue(el, value);
                  \(allowSensitive ? "" : "el.removeAttribute('data-wsurf-contact'); el.removeAttribute('data-wsurf-autofilled');")
                  \(allowSensitive ? "const stored = el.isContentEditable ? el.textContent : el.value;" : "")
                  const retained = \(allowSensitive ? "stored === value" : "R.valueState(\(found.ref)) === 'matched'");
                  if (\(submit ? "true" : "false") && retained) { R.pressEnter(el); }
                  return JSON.stringify({ ok: true, retained, \(allowSensitive ? "stored, sensitive," : "") submitted: \(submit ? "true" : "false") && retained });
                """)
            guard let object = await evaluateAction(script, fallback: typeFallback(submit: submit), in: webView) else {
                return "The page didn't respond to typing."
            }
            if let error = object["error"] as? String { return error }
            if object["unavailable"] as? Bool == true {
                return "The field is disabled or read-only. Read the page for available controls."
            }
            if object["refused"] as? Bool == true {
                return
                    "“\(found.label)” looks like a password, payment, or other sensitive field (a code, or an account or ID number). The user has to fill it themselves."
            }
            guard object["ok"] as? Bool == true else { return Self.staleMessage }
            AgentAuthoredText.record(in: webView)
            let submitted = object["submitted"] as? Bool == true
            let status = submit && !submitted
                ? "The field did not retain the requested value; submission was not attempted. Inspect the current page before retrying."
                : "Typed into “\(found.label)”\(allowSensitive ? " (sensitive field, value hidden)" : "")\(submitted ? " and requested submission" : "")."
            // A sensitive field cannot be read back through the runtime, so a secret was checked by the script that typed it.
            if allowSensitive, let stored = object["stored"] as? String {
                secretWritten?(
                    SecretWrite(
                        typed: text, stored: stored, isSensitiveField: object["sensitive"] as? Bool == true,
                        retained: object["retained"] as? Bool == true))
            }
            if allowSensitive, object["retained"] as? Bool != true {
                return "The page did not retain the requested value. Inspect validation messages before retrying."
            }
            return await finishValueAction(
                status: status, ref: found.ref, documentID: observation(in: webView)?.documentID,
                submissionRequested: submitted, knownRetained: allowSensitive, refreshControls: refreshControls, in: webView)
        }
    }

    /// What stands for the script's answer when typing (with `submit`) left the page before the answer came back. The field kept
    /// the value, since Enter was pressed only for a retained one, so a secret entry must not be reported as not retained.
    static func typeFallback(submit: Bool) -> [String: Any] {
        ["ok": true, "retained": true, "submitted": submit]
    }

    /// What a secret entry came to once the page had it.
    struct SecretWrite {
        let typed: String
        /// What the field holds now. It differs from `typed` when the page reformatted it.
        let stored: String
        /// Whether the page driver treats the field as sensitive (password, one-time code, card, account number).
        let isSensitiveField: Bool
        /// Whether the field kept exactly what was typed.
        let retained: Bool
    }

    /// A secret goes into the page's own document only: a frame (or a selected frame) could belong to another origin than the
    /// developer site the grant covers.
    static let secretInFrameMessage = "A secret can only be typed into the page itself, not into a frame."
    private static let secretFieldGuard = """
        if (el.ownerDocument !== document) {
          return JSON.stringify({ error: '\(secretInFrameMessage)' });
        }
        const sensitive = R.isSensitiveSecret(el);
        """

    static func selectOption(
        _ option: String,
        ref: Int,
        field: String,
        in webView: BrowserPage,
        announced: Bool = false,
        refreshControls: Bool = true
    ) async -> String {
        guard let encodedOption = jsonString(option) else { return "Could not encode the option." }
        let resolved = await resolve(ref: ref, label: field, kinds: #"["select"]"#, in: webView)
        switch resolved {
        case .failure(let message):
            return message
        case .success(let found):
            await announce(ref: found.ref, in: webView, pause: announced)
            if let error = await prepareAction(ref: found.ref, in: webView) {
                return error
            }
            let script = scripted(
                """
                  const el = window.__wsurfRefs[\(found.ref) - 1];
                  if (!el || !el.isConnected || el.tagName !== 'SELECT') { return JSON.stringify({ stale: true }); }
                  if (R.isSensitiveSecret(el)) { return JSON.stringify({ refused: true }); }
                  const error = R.actionable(el);
                  if (error) return JSON.stringify({ error });
                  if (el.readOnly || el.getAttribute('aria-readonly') === 'true') return JSON.stringify({ error: 'This control is read-only.' });
                  const want = R.norm(\(encodedOption)).toLowerCase();
                  const options = Array.from(el.options);
                  let matches = options.filter(o => R.norm(o.value).toLowerCase() === want);
                  if (!matches.length) matches = options.filter(o => R.norm(o.text).toLowerCase() === want);
                  if (!matches.length) matches = options.filter(o => R.norm(o.text).toLowerCase().includes(want));
                  if (matches.length > 1) return JSON.stringify({ error: 'Several options match. Inspect the control and use an exact value or label.' });
                  const match = matches[0];
                  if (!match) {
                    return JSON.stringify({ ok: false, options: options.slice(0, 8).map(o => R.norm(o.text).slice(0, 60)) });
                  }
                  if (match.disabled || match.closest('optgroup[disabled]')) return JSON.stringify({ error: 'That option is disabled.' });
                  R.expectValue(el, match.value);
                  for (const o of options) { o.selected = false; }
                  match.selected = true;
                  el.value = match.value;
                  el.removeAttribute('data-wsurf-contact');
                  el.removeAttribute('data-wsurf-autofilled');
                  const view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
                  el.dispatchEvent(new (view.Event)('input', { bubbles: true }));
                  el.dispatchEvent(new (view.Event)('change', { bubbles: true }));
                  return JSON.stringify({ ok: true, selected: R.norm(match.text).slice(0, 120) });
                """)
            guard let object = await evaluateJSON(script, in: webView) else {
                return "The page didn't respond to the selection."
            }
            if let error = object["error"] as? String { return error }
            if object["refused"] as? Bool == true {
                return "“\(found.label)” is a sensitive payment field. The user has to fill it themselves."
            }
            if object["ok"] as? Bool != true {
                if let options = object["options"] as? [String], !options.isEmpty {
                    return PageOutputBudget.prefix("No option matches “\(option)” in “\(found.label)”. Options: \(options.joined(separator: " | "))", fitting: outputBudget.totalCharacters - 100)
                }
                return Self.staleMessage
            }
            let selected = PageOutputBudget.prefix(object["selected"] as? String ?? option, fitting: 120)
            let status = "Selected “\(selected)” in “\(found.label)”."
            return await finishValueAction(
                status: status, ref: found.ref, documentID: observation(in: webView)?.documentID,
                refreshControls: refreshControls, in: webView)
        }
    }

    static func scroll(direction: String, ref: Int = 0, in webView: BrowserPage) async -> String {
        guard ["up", "down", "left", "right"].contains(direction) else { return "Use up, down, left, or right." }
        guard PageAutomationGuard.allowsExecution else { return staleMessage }
        if ref > 0, !(await validateObservation(in: webView, ref: ref)) {
            return await referenceFailureMessage(ref: ref, in: webView)
        }
        let horizontal = direction == "left" || direction == "right"
        let sign = direction == "up" || direction == "left" ? -1 : 1
        let script = scripted(
            """
            let el = \(ref) > 0 ? window.__wsurfRefs[\(ref) - 1] : document.scrollingElement;
            const horizontal = \(horizontal);
            const canScroll = e => horizontal ? e.scrollWidth > e.clientWidth + 1 : e.scrollHeight > e.clientHeight + 1;
            while (el && !canScroll(el)) el = el.parentElement || el.getRootNode()?.host;
            if (!el) return JSON.stringify({ error: 'No scrollable container in that direction.' });
            const before = horizontal ? el.scrollLeft : el.scrollTop;
            el.scrollBy({ left: horizontal ? el.clientWidth * 0.8 * \(sign) : 0,
              top: horizontal ? 0 : el.clientHeight * 0.8 * \(sign), behavior: 'instant' });
            const after = horizontal ? el.scrollLeft : el.scrollTop;
            return JSON.stringify({ moved: Math.abs(after - before) > 0.5 });
            """)
        guard let result = await evaluateJSON(script, in: webView) else { return staleMessage }
        if let error = result["error"] as? String { return error }
        await PageSettle.untilQuiet(webView, ceiling: min(.milliseconds(900), PageSettle.limits.quietCeiling))
        let status = result["moved"] as? Bool == true ? "Scrolled \(direction)." : "Already at the \(direction) scroll boundary."
        if feedbackMode == .delta {
            return status
        }
        return status + "\n" + (await PageAutomationGuard.withCurrentDocument(in: webView) {
            await snapshot(webView, viewportOnly: ref == 0)
        })
    }

    static func goBack(in webView: BrowserPage) async -> String {
        guard PageAutomationGuard.allowsExecution else { return staleMessage }
        guard webView.canGoBack else { return "There is no page to go back to." }
        webView.goBack()
        return "Went back. " + (await settleAndSnippet(webView))
    }

    // MARK: - Announcing

    static let announcePause: Duration = .milliseconds(450)

    @TaskLocal static var pauseSleeper: @Sendable (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    private static let ringLife = 1200

    static func announce(ref: Int, in webView: BrowserPage, pause: Bool) async {
        guard PageAutomationGuard.allowsExecution, await selectedFrameIsLive(in: webView) else { return }
        let script = scripted(
            """
              const el = window.__wsurfRefs[\(ref) - 1];
              if (el && el.isConnected) {
                el.scrollIntoView({ block: 'center' });
                R.highlight(el, \(ringLife));
              }
              return true;
            """)
        _ = try? await webView.evaluateJavaScript(script, in: selectedFrame?.frame, contentWorld: PageAutomationGuard.world)
        if pause {
            // Nobody watches a parked page, and an MCP call shows the ring without waiting for it (`announceDuration`).
            await pauseSleeper(webView.isParked ? .zero : announceDuration ?? announcePause)
        }
    }

    /// How long an announced action waits after the ring shows. Nil keeps `announcePause`; MCP calls set zero, so the ring
    /// renders without blocking the action.
    @TaskLocal static var announceDuration: Duration?

    // MARK: - Resolution

    struct Resolved {
        let ref: Int
        let label: String
        let disabled: Bool
        let context: String
    }

    enum Resolution {
        case success(Resolved)
        case failure(String)
    }

    static let staleMessage =
        "That element is gone - the page has changed since it was read. Use readPage and act on the fresh refs."

    static func resolve(ref: Int, label: String, kinds: String, in webView: BrowserPage) async -> Resolution {
        guard ref > 0 || !label.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .failure("Say which element: a [ref] number from readPage, or a visible label.")
        }
        if ref > 0, !(await validateObservation(in: webView, ref: ref)) {
            return .failure(await referenceFailureMessage(ref: ref, in: webView))
        }
        if ref == 0, expectedObservation != nil, !(await validateObservation(in: webView)) {
            return .failure(staleMessage)
        }
        if ref == 0, expectedObservation == nil {
            _ = await snapshot(webView, lookingFor: label)
        }
        guard let encodedLabel = jsonString(label) else { return .failure("Could not encode that label.") }
        let script = scripted(
            """
              const found = R.resolve(\(ref), \(encodedLabel), \(kinds));
              if (found.stale) { return JSON.stringify({ stale: true }); }
              if (found.ambiguous) { return JSON.stringify({ ambiguous: true }); }
              if (found.options) { return JSON.stringify({ options: found.options }); }
              const el = found.el;
              const kind = R.kindOf(el) || 'button';
              const form = el.form || (el.closest && el.closest('form'));
              const context = R.norm([
                el.getAttribute && el.getAttribute('aria-label'),
                el.title,
                el.name,
                el.getAttribute && el.getAttribute('data-action'),
                el.getAttribute && el.getAttribute('formaction'),
                el.getAttribute && el.getAttribute('onclick'),
                form && form.getAttribute('action'),
                form && form.getAttribute('aria-label'),
                form && form.innerText
              ].filter(Boolean).join(' ')).slice(0, 800);
              return JSON.stringify({
                ref: el.__wsurfRef || window.__wsurfRefs.push(el),
                label: R.labelOf(el, kind),
                disabled: R.disabled(el) ? 1 : 0,
                context
              });
            """)
        guard let object = await evaluateJSON(script, in: webView) else {
            return .failure("The page didn't respond. It may still be loading - try readPage.")
        }
        if object["stale"] as? Bool == true {
            return .failure(staleMessage)
        }
        if object["ambiguous"] as? Bool == true {
            return .failure("Several controls match. Use readPage and choose a specific ref.")
        }
        if let options = object["options"] as? [String] {
            let message = options.isEmpty
                ? "Nothing on the page matches that. Use readPage to see what's there."
                : "Nothing matches “\(label)”. Present: \(options.joined(separator: " | "))"
            return .failure(PageOutputBudget.prefix(message, fitting: outputBudget.totalCharacters - 100))
        }
        guard let foundRef = object["ref"] as? Int else {
            return .failure("The page didn't respond. It may still be loading - try readPage.")
        }
        return .success(
            Resolved(
                ref: foundRef,
                label: object["label"] as? String ?? label,
                disabled: object["disabled"] as? Int == 1,
                context: object["context"] as? String ?? ""
            ))
    }

    // MARK: - Helpers

    static func settleAndSnippet(_ webView: BrowserPage, refreshControls: Bool = true) async -> String {
        await PageSettle.afterInteraction(webView)
        if feedbackMode == .delta { return "" }
        guard refreshControls else { return "The page now shows: \(await snippet(of: webView))" }
        return await PageAutomationGuard.withCurrentDocument(in: webView) {
            await snapshot(webView)
        }
    }

    private static func snippet(of webView: BrowserPage) async -> String {
        guard PageAutomationGuard.allowsExecution, await selectedFrameIsLive(in: webView) else { return "" }
        let script = scripted("return R.viewportText(1200);")
        let text = (try? await webView.evaluateJavaScript(script, in: selectedFrame?.frame, contentWorld: PageAutomationGuard.world)) as? String ?? ""
        guard PageAutomationGuard.allowsExecution, await selectedFrameIsLive(in: webView) else { return "" }
        return text
    }

    /// `userGesture` only for an action the person asked for (click, type): WSurf's reads never count as their activation.
    static func evaluateJSON(_ script: String, userGesture: Bool = false, in webView: BrowserPage) async -> [String: Any]? {
        if userGesture {
            // An agent's gesture never opens a chooser or menu nobody planned (`BrowserPage.markAutomatedInput`).
            webView.markAutomatedInput()
        }
        guard PageAutomationGuard.allowsExecution,
            await selectedFrameIsLive(in: webView),
            let raw = (try? await webView.evaluateJavaScript(
                script, in: selectedFrame?.frame, contentWorld: PageAutomationGuard.world, userGesture: userGesture
            )) as? String,
            PageAutomationGuard.allowsExecution,
            await selectedFrameIsLive(in: webView),
            let data = raw.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }
    static func selectedFrameIsLive(in page: BrowserPage) async -> Bool {
        guard let selectedFrame else { return true }
        return await PageFrameRegistry.shared.isLive(selectedFrame, in: page)
    }

    static func automationSnapshot(in webView: BrowserPage) async -> String? {
        guard PageAutomationGuard.allowsExecution, await selectedFrameIsLive(in: webView) else { return nil }
        return
            (try? await webView.evaluateJavaScript(
                "window.__wsurfSnapshot", in: selectedFrame?.frame, contentWorld: PageAutomationGuard.world
            )) as? String
    }

    static func jsonString(_ value: String) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension PageDriver {
    /// The subset of `refs` that currently resolve to sensitive secret fields (`R.isSensitiveSecret(el)`), used to
    /// automatically enable secret entry scrubbing and masking on password/OTP writes without requiring `secret: true`.
    static func sensitiveSecretRefs(_ refs: [Int], in webView: BrowserPage) async -> Set<Int> {
        let unique = Array(Set(refs.filter { $0 > 0 })).sorted()
        guard !unique.isEmpty else { return [] }
        let list = unique.map(String.init).joined(separator: ",")
        let script = scripted("""
            const matched = [];
            for (const ref of [\(list)]) {
              const el = window.__wsurfRefs[ref - 1];
              if (el && el.isConnected && R.matchesRef(ref) && R.isSensitiveSecret(el)) matched.push(ref);
            }
            return JSON.stringify({ refs: matched });
            """)
        guard let object = await evaluateJSON(script, in: webView),
            let matched = object["refs"] as? [Int]
        else { return [] }
        return Set(matched)
    }

    /// Whether `webView`'s current document shows a visible login/password form.
    static func hasLoginForm(in webView: BrowserPage) async -> Bool {
        let script = scripted("return JSON.stringify({ hasLoginForm: R.hasLoginForm() });")
        guard let object = await evaluateJSON(script, in: webView) else { return false }
        return object["hasLoginForm"] as? Bool == true
    }

    /// The current document's runtime ID and whether it holds any live filled sensitive field (password, OTP, card,
    /// sticky `data-wsurf-password`, autofilled username, or contact field). Returns nil when the page did not respond
    /// (callers fail closed).
    static func protectedSecretState(in webView: BrowserPage) async -> (documentID: String, hasFilledSensitive: Bool)? {
        let script = scripted(
            "return JSON.stringify({ document: R.documentID, hasFilledSensitive: R.hasFilledSensitiveField() });")
        guard let object = await evaluateJSON(script, in: webView),
            let documentID = object["document"] as? String
        else { return nil }
        return (documentID, object["hasFilledSensitive"] as? Bool == true)
    }

    /// Outcome of a blind WSurf Vault fill triggered by `requestUserLogin` after user approval.
    struct VaultFillResult: Sendable {
        let ok: Bool
        let documentID: String?
        let fieldsFilled: [String]
        let submitted: Bool
        let error: String?
    }

    /// Writes approved Vault credentials directly into the main document's login form using `callAsyncJavaScript`
    /// arguments (passed as structured arguments in WebKit and CDP JSON-encoded function arguments in Chromium rather
    /// than interpolating credentials into the script body) and never targeting iframes.
    /// Re-verifies `expectedOrigin` both natively against `webView.url` immediately before running and in-page against
    /// `location.origin` before touching any input element.
    static func fillVaultLogin(
        username: String, password: String, submit: Bool, expectedOrigin: String, in webView: BrowserPage
    ) async -> VaultFillResult {
        guard selectedFrame == nil, PageAutomationGuard.allowsExecution else {
            return VaultFillResult(
                ok: false, documentID: nil, fieldsFilled: [], submitted: false,
                error: "Page access changed before credentials could be filled.")
        }
        guard !expectedOrigin.isEmpty, let currentURL = webView.url, SitePermissions.origin(for: currentURL) == expectedOrigin else {
            return VaultFillResult(
                ok: false, documentID: nil, fieldsFilled: [], submitted: false,
                error: "The page navigated to another origin before credentials could be filled.")
        }
        let body = scriptedAsync("""
            if (typeof expectedOrigin !== 'string' || !expectedOrigin || location.origin !== expectedOrigin) {
              return JSON.stringify({ error: 'The page navigated to another origin before credentials could be filled.' });
            }
            if (!document.body) return JSON.stringify({ error: 'The page has no body to fill.' });
            const isPassword = el => el.tagName === 'INPUT' && el.ownerDocument === document && R.visible(el)
              && !R.disabled(el) && !el.readOnly && el.getAttribute('aria-readonly') !== 'true'
              && (((el.type || '') + '').toLowerCase() === 'password'
                || /(?:^| )(?:current-password|new-password)(?: |$)/.test(R.norm(el.autocomplete).toLowerCase()));
            const isUsername = el => el.tagName === 'INPUT' && el.ownerDocument === document && R.visible(el)
              && !R.disabled(el) && !el.readOnly && el.getAttribute('aria-readonly') !== 'true'
              && ['text', 'email', 'tel', 'search', 'url', ''].includes(((el.type || 'text') + '').toLowerCase())
              && !R.isSensitiveSecret(el);
            const all = Array.from(R.walk(document.body)).filter(el => el.ownerDocument === document);
            const pw = all.find(isPassword) || null;
            let user = null;
            if (pw && pw.form) {
              const formInputs = Array.from(pw.form.elements || []).filter(isUsername);
              const pwIdx = Array.from(pw.form.elements || []).indexOf(pw);
              const before = formInputs.filter(el => Array.from(pw.form.elements || []).indexOf(el) < pwIdx);
              user = before.find(el => /(?:username|email)/i.test((el.autocomplete || '') + ' ' + (el.name || '') + ' ' + (el.id || '') + ' ' + (el.type || '')))
                || before[before.length - 1] || formInputs[0] || null;
            } else if (pw) {
              const pwIdx = all.indexOf(pw);
              const before = all.slice(0, pwIdx).filter(isUsername);
              user = before.find(el => /(?:username|email)/i.test((el.autocomplete || '') + ' ' + (el.name || '') + ' ' + (el.id || '') + ' ' + (el.type || '')))
                || before[before.length - 1] || null;
            } else {
              user = all.find(el => isUsername(el) && /(?:username|email|login)/i.test((el.autocomplete || '') + ' ' + (el.name || '') + ' ' + (el.id || '') + ' ' + (el.type || ''))) || null;
            }
            if (!pw && !user) return JSON.stringify({ error: 'No visible login fields were found on this page.' });
            const filled = [];
            if (user && typeof uVal === 'string' && uVal.length > 0) {
              user.setAttribute('data-wsurf-autofilled', '');
              R.setValue(user, uVal);
              filled.push('username');
            }
            if (pw && typeof pVal === 'string' && pVal.length > 0) {
              pw.setAttribute('data-wsurf-password', '');
              R.setValue(pw, pVal);
              filled.push('password');
            }
            if (!filled.length) return JSON.stringify({ error: 'No matching login fields could be filled.' });
            let submitted = false;
            if (shouldSubmit === true) {
              const anchor = pw || user;
              R.pressEnter(anchor);
              submitted = true;
            }
            return JSON.stringify({ ok: true, document: R.documentID, filled, submitted });
            """)
        let raw: Any?
        var dispatched = false
        do {
            raw = try await webView.callAsyncJavaScript(
                body,
                in: nil,
                contentWorld: PageAutomationGuard.world,
                prepareArguments: { [
                    "uVal": username, "pVal": password, "shouldSubmit": submit, "expectedOrigin": expectedOrigin,
                ] },
                dispatchState: { dispatched = $0 }
            )
        } catch {
            if !dispatched || error is CancellationError || Task.isCancelled {
                return VaultFillResult(
                    ok: false, documentID: nil, fieldsFilled: [], submitted: false,
                    error: "Page access changed before credentials could be filled."
                )
            }
            // A synchronous form submit can interrupt the reply after the command reaches the engine.
            if submit, webView.isLoading {
                let fallbackFilled = [username.isEmpty ? nil : "username", password.isEmpty ? nil : "password"].compactMap { $0 }
                return VaultFillResult(ok: true, documentID: observation(in: webView)?.documentID, fieldsFilled: fallbackFilled, submitted: true, error: nil)
            }
            return VaultFillResult(ok: false, documentID: nil, fieldsFilled: [], submitted: false, error: "The page did not respond to login fill.")
        }
        guard let text = raw as? String,
            let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return VaultFillResult(ok: false, documentID: nil, fieldsFilled: [], submitted: false, error: "The page did not respond to login fill.")
        }
        if let error = object["error"] as? String {
            return VaultFillResult(ok: false, documentID: nil, fieldsFilled: [], submitted: false, error: error)
        }
        guard object["ok"] as? Bool == true else {
            return VaultFillResult(ok: false, documentID: nil, fieldsFilled: [], submitted: false, error: Self.staleMessage)
        }
        return VaultFillResult(
            ok: true,
            documentID: object["document"] as? String ?? observation(in: webView)?.documentID,
            fieldsFilled: object["filled"] as? [String] ?? [],
            submitted: object["submitted"] as? Bool == true,
            error: nil
        )
    }
}
