import SeatCore
import Testing

@Suite struct SecretWordsTests {
    @Test(arguments: ["Password", "New password", "비밀번호", "비밀 번호", "인증번호", "보안 코드", "PIN", "pin_code", "OTP", "one-time code", "userPwd", "CVC", "Verification code", "암호",
                      "Code", "Enter the code:", "Token", "access_token", "API key", "apiKey", "Card number", "Card no.", "Credit card", "Recovery phrase", "Seed phrase",
                      "코드", "복구 코드", "승인번호", "토큰", "API 키", "카드번호", "카드 번호", "복구 구문", "주민등록번호", "暗証番号",
                      "Secret", "Client secret", "Security number", "Passport number", "Passport no.", "PUK", "P I N", "P.I.N.", "여권번호", "일회용 번호", "Clave", "Código",
                      "验证码", "신용카드", "Total card number"])
    func fieldMayBeSecret(label: String) { #expect(SecretWords.areIn(label)) }

    @Test(arguments: ["To", "받는 사람", "Subject", "Shipping address", "Compass", "Pinned", "암호화 방식", "Spinning", "Amount", "",
                      "Zip code", "우편 코드", "Account number", "계좌번호", "Memo", "Keyword", "Keynote", "Encode", "바코드", "레코드", "Business card", "키워드", "금액",
                      "Credit card payment amount", "신용카드 결제 금액", "Token amount", "Total (debit card)", "Bank code", "은행 코드", "Código postal", "Secretary",
                      "Passport", "Enclave"])
    func fieldIsNotSecretByItsWords(label: String) { #expect(!SecretWords.areIn(label)) }
}
