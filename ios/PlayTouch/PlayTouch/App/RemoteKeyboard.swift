import UIKit

/// 隱藏的文字框：它是第一回應者，iPhone 的鍵盤才會出現。
/// 空的時候按退格不會產生 editingChanged，所以另外攔 deleteBackward（遊戲那邊可能還有字）。
final class RemoteTextField: UITextField {
    var onEmptyBackspace: (() -> Void)?

    override func deleteBackward() {
        let wasEmpty = (text ?? "").isEmpty
        super.deleteBackward()
        if wasEmpty { onEmptyBackspace?() }
    }

    override func caretRect(for position: UITextPosition) -> CGRect { .zero }
}

/// 遠端鍵盤（原生版）。host 回報遊戲有文字框取得焦點（status.keyboard.active）時，
/// 自動讓隱藏的文字框成為第一回應者（原生 App 可以直接叫出鍵盤），輸入的差異用 TextDiff 轉成 text 操作送出，
/// 鍵盤上方的小預覽列（inputAccessoryView）顯示目前的字。鍵盤是覆蓋在畫面上，不縮小影像，觸控照常可用。
/// 密碼欄位：不預填、預覽只顯示 •，文字從不寫進日誌。
@MainActor
final class RemoteKeyboard: NSObject, UITextFieldDelegate {
    let field = RemoteTextField(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    var onReopenAvailable: ((Bool) -> Void)?   // 遊戲還在要文字、但鍵盤被使用者收起來時為 true

    private weak var session: PlaySession?
    private let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 320, height: 44), inputViewStyle: .keyboard)
    private let preview = UILabel()
    private var state = KeyboardState.inactive
    private var lastSent = ""
    private var lastTyped = Date.distantPast
    private var forceSync = false
    private var dismissed = false

    init(session: PlaySession) {
        self.session = session
        super.init()
        field.alpha = 0                      // 不能用 isHidden（隱藏的 view 不能成為第一回應者）
        field.delegate = self
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.addAction(UIAction { [weak self] _ in self?.edited() }, for: .editingChanged)
        field.onEmptyBackspace = { [weak self] in
            self?.session?.sendText([TextOp(backspace: 1)])
            self?.lastTyped = Date()
        }
        buildBar()
        field.inputAccessoryView = bar
    }

    private func buildBar() {
        bar.allowsSelfSizing = true
        preview.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
        preview.textColor = .label
        preview.lineBreakMode = .byTruncatingHead
        preview.translatesAutoresizingMaskIntoConstraints = false
        var cfg = UIButton.Configuration.plain()
        cfg.image = UIImage(systemName: "keyboard.chevron.compact.down")
        let hide = UIButton(configuration: cfg)
        hide.accessibilityLabel = NSLocalizedString("Hide keyboard", comment: "")
        hide.addAction(UIAction { [weak self] _ in self?.dismiss() }, for: .touchUpInside)
        hide.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(preview)
        bar.addSubview(hide)
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 44),
            preview.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 16),
            preview.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            preview.trailingAnchor.constraint(equalTo: hide.leadingAnchor, constant: -8),
            hide.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            hide.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            hide.widthAnchor.constraint(equalToConstant: 44),
        ])
    }

    // MARK: host -> 鍵盤
    func apply(_ k: KeyboardState) {
        defer { state = k }
        guard k.active else {
            if state.active { field.resignFirstResponder() }
            field.text = ""
            lastSent = ""
            forceSync = false
            setDismissed(false)
            refreshPreview()
            return
        }
        let rising = !state.active
        if rising || k.secure != state.secure {
            let wasFirst = field.isFirstResponder
            if wasFirst { field.resignFirstResponder() }   // 改 isSecureTextEntry 要在不是第一回應者的時候
            applyTraits(k)
            field.text = k.secure ? "" : k.text
            lastSent = field.text ?? ""
            lastTyped = .distantPast
            forceSync = false
            setDismissed(false)
            field.becomeFirstResponder()
        } else {
            if k.keyboardType != state.keyboardType || k.returnKeyType != state.returnKeyType {
                applyTraits(k)
                if field.isFirstResponder { field.reloadInputViews() }
            }
            resync(k)
            if !field.isFirstResponder && !dismissed { field.becomeFirstResponder() }   // 例如 App 回到前景之後
        }
        refreshPreview()
    }

    private func applyTraits(_ k: KeyboardState) {
        field.isSecureTextEntry = k.secure
        field.keyboardType = UIKeyboardType(rawValue: k.keyboardType) ?? .default
        field.returnKeyType = UIReturnKeyType(rawValue: k.returnKeyType) ?? .default
    }

    /// 遊戲端的字和本地不同（遊戲改了字、字數上限、送出後被清掉）：停手一下之後以遊戲為準。
    private func resync(_ k: KeyboardState) {
        guard !k.secure, field.markedTextRange == nil, let session, !session.hasPendingText, k.text != (field.text ?? "") else { return }
        let settled = max(lastTyped, session.textSettledAt)
        let quiet = Date().timeIntervalSince(settled)
        guard forceSync ? quiet > 0.5 : quiet > 1.5 else { return }
        field.text = k.text
        lastSent = k.text
        forceSync = false
    }

    // MARK: 鍵盤 -> host
    private func edited() {
        guard field.markedTextRange == nil else { refreshPreview(); return }   // 注音 / 拼音組字中：等選字完成
        let value = field.text ?? ""
        session?.sendText(TextDiff.ops(from: lastSent, to: value))
        lastSent = value
        lastTyped = Date()
        refreshPreview()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        edited()
        session?.sendText([TextOp(submit: true)])
        forceSync = true
        lastTyped = Date()
        if state.secure { field.text = ""; lastSent = ""; refreshPreview() }
        return false
    }

    // MARK: 顯示
    private func refreshPreview() {
        let text = field.text ?? ""
        preview.text = state.secure ? String(repeating: "•", count: text.count) : text
    }

    func dismiss() {
        setDismissed(true)
        field.resignFirstResponder()
    }

    func reopen() {
        setDismissed(false)
        field.becomeFirstResponder()
    }

    func resign() {
        field.resignFirstResponder()
    }

    private func setDismissed(_ value: Bool) {
        dismissed = value
        onReopenAvailable?(value && state.active)
    }
}
