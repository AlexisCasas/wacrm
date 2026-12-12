# Commercial payment pending badge (NO-GO until QA)

Portado sobre la base productiva Olva: 759305fb. No production changes, no merge, no migrations executed.

- The send_message Flow editor has an opt-in checkbox, OFF by default. Configure only the payment-methods delivery node after QA; no keyword matching.
- After a successful WhatsApp send the Flow writes a separate marker with expiry = send + 24h. It is not an order or contact tag. Customer replies do not clear it. A new successful marked send resets the 24h window.
- Only Commercial and Supervisor view/filter it. Logistics is blocked both by RLS and UI gating.
- Expiry is hidden client-side and filtered server-side; records are retained for audit without a deletion job.
- Validate RLS with synthetic accounts/roles, existing Flows unchanged, Meta success/failure, 24h expiry, concurrent sends, TypeScript/CI and QA VPS isolation before GO. Las pruebas del portado deben ejecutarse en CI, y QA VPS real sigue pendiente.
