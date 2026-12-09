# SHALOM-VR: OCR for corrected vouchers (QA only)

- Reuses the existing configured Shalom OCR provider. No credentials or provider settings are added.
- Adds a POST endpoint to read a **pending** candidate's private storage file, gated by the existing global flags, the account's replacement flag, authenticated Logistics/Supervisor access and rate limits.
- Returns suggestions for number, code, destination and recipient DNI only when confidence is >= 0.75 and format is valid.
- Operator must review and save manually; OCR never saves review, activates a replacement, changes logistics, payments or sends Meta messages.
- No SQL migration or change to the original voucher OCR pipeline.
- If OCR is not configured, unavailable, uncertain or fails, manual entry remains fully available.
- Potential privacy consideration: when configured, the existing provider receives the candidate file on explicit operator action, as it already does for original vouchers.
- **Not deployed**. Test against synthetic PDFs/images in isolated QA, verify account separation, failed provider, concurrency/timeouts, low confidence and human override before approval.
