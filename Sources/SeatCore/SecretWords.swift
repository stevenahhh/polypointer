import Foundation

/// Words that say that a field may hold a password or a code. The value of such a field is never shown. The list
/// cannot be complete, so it is only used together with what a driver knows for certain, such as a secure field.
public enum SecretWords {
    // Compiled once. A class of Foundation, because the literals of Swift cannot look at what stands before a match.
    private static let pattern = try! NSRegularExpression(pattern: [
        "passw|passcode|passphrase|passkey|kennwort|contrase|mot de passe|비밀 ?번호|암호(?!화|학)|패스워드|(?<![가-힣])비번",
        "핀 ?번호|(?:인증|보안|확인) ?(?:번호|코드)|パスワード|密码|密碼|пароль|senha|wachtwoord|lösenord|passord|hasło|şifre|mật khẩu",
        "(?:security|verification|one.?time|auth|sms|2fa) ?code",
        "(?<![a-z])(?!compass|bypass|surpass|trespass)(?:[a-z]*pw|pwd|psw|pword|[a-z]{0,5}pass|otp|pin|cvc|cvv)(?![a-z])",
    ].joined(separator: "|"))

    public static func areIn(_ text: String) -> Bool {
        let plain = text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression).lowercased()
            .replacingOccurrences(of: "[_.\\d-]+", with: " ", options: .regularExpression)
        return pattern.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)) != nil
    }
}
