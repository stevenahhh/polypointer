import SeatCore
import Testing

@Suite struct SecretWordsTests {
    @Test(arguments: ["Password", "New password", "비밀번호", "비밀 번호", "인증번호", "보안 코드", "PIN", "pin_code", "OTP", "one-time code", "userPwd", "CVC", "Verification code", "암호"])
    func fieldMayBeSecret(label: String) { #expect(SecretWords.areIn(label)) }

    @Test(arguments: ["To", "받는 사람", "Subject", "Shipping address", "Compass", "Pinned", "암호화 방식", "Spinning", "Amount", ""])
    func fieldIsNotSecretByItsWords(label: String) { #expect(!SecretWords.areIn(label)) }
}
