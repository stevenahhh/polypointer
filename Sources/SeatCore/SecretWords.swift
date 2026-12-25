import Foundation

/// Words that say that a field may hold a password, a code, a key or the number of a card. The value of such a field
/// is never shown. The number of an account is no such word, because a transfer is approved by it. The list cannot be complete, so it is only used together with what a driver knows for certain, such as a secure field.
public enum SecretWords {
    // Compiled once. A class of Foundation, because the literals of Swift cannot look at what stands before a match.
    private static let pattern = try! NSRegularExpression(pattern: [
        "passw|passcode|passphrase|passkey|kennwort|contrase|mot de passe|비밀 ?번호|암호(?!화|학)|패스워드|(?<![가-힣])비번",
        "핀 ?번호|(?:인증|보안|확인) ?(?:번호|코드)|パスワード|密码|密碼|пароль|senha|wachtwoord|lösenord|passord|hasło|şifre|mật khẩu",
        "(?:security|verification|one.?time|auth|sms|2fa) ?code|(?<!(?:zip|post|postal|area|country) )(?<![a-z])codes?(?![a-z])",
        "(?<!(?:우편|국가|지역) ?)(?<![가-힣])코드(?![가-힣])|(?:복구|승인|일회용|접속) ?코드|승인 ?번호|暗証番号|認証コード",
        "(?<![a-z])tokens?(?![a-z])|토큰|(?:api|secret|private|access|license|recovery|encryption) ?keys?(?![a-z])",
        "(?:api|비밀|개인|액세스|암호화|복구) ?키(?![가-힣])|(?:recovery|seed|secret|backup) ?(?:phrase|words?)|mnemonic|(?:복구|시드) ?(?:구문|문구|단어)|니모닉",
        "card ?(?:number|no|#)(?![a-z])|(?:credit|debit) ?card|카드 ?번호|(?:신용|체크) ?카드|주민(?:등록)? ?번호|social security|(?<![a-z])ssn(?![a-z])",
        "(?<![a-z])(?!compass|bypass|surpass|trespass)(?:[a-z]*pw|pwd|psw|pword|[a-z]{0,5}pass|otp|pin|cvc|cvv)(?![a-z])",
    ].joined(separator: "|"))

    public static func areIn(_ text: String) -> Bool {
        let plain = text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression).lowercased()
            .replacingOccurrences(of: "[_.\\d-]+", with: " ", options: .regularExpression)
        return pattern.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)) != nil
    }
}
