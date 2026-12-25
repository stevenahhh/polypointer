import Foundation

/// Words that say that a field may hold a password, a code, a key or the number of a card. The value of such a field
/// is never shown. The number of an account is no such word, because a transfer is approved by it. The list cannot be
/// complete, so it is only used together with what a driver knows for certain, such as a secure field.
public enum SecretWords {
    // Compiled once. A class of Foundation, because the literals of Swift cannot look at what stands before a match.
    private static let certain = try! NSRegularExpression(pattern: [
        "passw|passcode|passphrase|passkey|kennwort|contrase|mot de passe|비밀 ?번호|암호(?!화|학)|패스워드|(?<![가-힣])비번",
        "핀 ?번호|(?:인증|보안|확인) ?(?:번호|코드)|パスワード|密码|密碼|пароль|senha|wachtwoord|lösenord|passord|hasło|şifre|mật khẩu",
        "(?:security|verification|one.?time|auth|sms|2fa) ?code|(?<!(?:zip|post|postal|area|country|bank|branch|sort|swift) )(?<![a-z])codes?(?![a-z])",
        "(?<!(?:우편|국가|지역|은행|지점) ?)(?<![가-힣])코드(?![가-힣])|(?:복구|승인|일회용|접속) ?코드|승인 ?번호|暗証番号|認証コード",
        "(?:api|secret|private|access|license|recovery|encryption) ?keys?(?![a-z])",
        "(?:api|비밀|개인|액세스|암호화|복구) ?키(?![가-힣])|(?:recovery|seed|secret|backup) ?(?:phrase|words?)|mnemonic|(?:복구|시드) ?(?:구문|문구|단어)|니모닉",
        "card ?(?:number|no|#)(?![a-z])|카드 ?번호|주민(?:등록)? ?번호|social security|(?<![a-z])ssn(?![a-z])",
        "(?<![a-z])(?!compass|bypass|surpass|trespass)(?:[a-z]*pw|pwd|psw|pword|[a-z]{0,5}pass|otp|pin|puk|cvc|cvv)(?![a-z])",
        "(?<![a-z])(?:secrets?|p i n|claves?|(?:security|passport) ?(?:number|no|#))(?![a-z])|(?:여권|일회용) ?번호|시크릿|验证码|驗證碼",
        "(?<![a-z])c[oó]digos?(?![a-z]| postal)",
    ].joined(separator: "|"))
    /// These also stand in the name of an amount, such as "Credit card payment amount", and then nothing is secret.
    private static let possible = try! NSRegularExpression(pattern: "(?<![a-z])tokens?(?![a-z])|토큰|(?:credit|debit) ?card|(?:신용|체크) ?카드")

    public static func areIn(_ text: String) -> Bool {
        let plain = FieldLabel(text)
        return plain.matches(certain) || plain.matches(possible) && !AmountWords.areIn(text)
    }
}

/// Words that say that a field holds an amount of money. The person has to see it before anything else.
public enum AmountWords {
    private static let pattern = try! NSRegularExpression(pattern: [
        "(?<![a-z])(?:amounts?|(?:sub|grand )?totals?|prices?|sum|cost|importe|monto|montant|prix|betrag|summe|preis)(?![a-z])",
        "금액|합계|총계|총액|총합|가격|대금|(?:결제|송금|이체|입금|출금) ?액(?!세스)|金額|合計|金额|合计|总额",
    ].joined(separator: "|"))

    public static func areIn(_ text: String) -> Bool { FieldLabel(text).matches(pattern) }
}

/// A label in lowercase, with its words apart and without digits and signs between them.
private struct FieldLabel {
    let plain: String

    init(_ text: String) {
        plain = text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression).lowercased()
            .replacingOccurrences(of: "[_.\\d-]+", with: " ", options: .regularExpression)
    }

    func matches(_ pattern: NSRegularExpression) -> Bool {
        pattern.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)) != nil
    }
}
