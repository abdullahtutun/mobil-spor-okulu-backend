# Abonelik ve mağaza içi satın alma (billing)

Mobil Spor Okulu (`public` marka) yönetim uygulaması paketleri App Store ve
Google Play'den abonelik olarak satar. Veli uygulaması ücretsizdir. Şema:
`db/migrations/0012_subscriptions.sql`; kod: `src/billing/`.

## Kim faturalanır

Yalnızca `schools.brand = 'public'` **ve** `schools.is_self_service` olan
okullar. Diğerleri (Dev Adım, sözleşmeli kurulumlar) her zaman
`status: 'exempt'`, `plan: null`, `athlete_limit: null`: sınırsız ve
yazılabilir.

## Paketler

Her pakette bütün özellikler var; şube sınırı yok. Tek sınır **canlı sporcu
sayısı** (`athletes.is_deleted is not true`).

| plan | sporcu | aylık ürün | yıllık ürün | fiyat (TL, KDV dahil, bilgi) |
|---|---|---|---|---|
| `trial` | 250 | — | — | 14 gün, kart yok (Profesyonel sınırı) |
| `baslangic` | 40 | `mso_baslangic_monthly` | `mso_baslangic_yearly` | 249 / 2.490 |
| `standart` | 100 | `mso_standart_monthly` | `mso_standart_yearly` | 449 / 4.490 |
| `profesyonel` | 250 | `mso_profesyonel_monthly` | `mso_profesyonel_yearly` | 799 / 7.990 |
| `kurumsal` | 600 | `mso_kurumsal_monthly` | `mso_kurumsal_yearly` | 1.499 / 14.990 |
| `enterprise` | elle | — | — | 600+ sporcu: "Fiyat al" (site, `site_leads.kind = 'enterprise_quote'`) |

Fiyatlar yalnızca mağazada tanımlıdır; sunucu fiyat bilmez. Sınırlar
`billing_plan_limit()`'tedir — bir paket değişirse orası, bu tablo ve mağaza
ürünleri birlikte değişir.

**Enterprise (elle, SQL editörü / service_role):**

```sql
update public.school_subscriptions
   set plan = 'enterprise', status = 'active', athlete_limit = 1200,  -- null = sınırsız
       current_period_ends_at = '2027-12-31', store = null, product_id = null
 where school_id = '<okul>';
-- elle muafiyet: status = 'exempt'
```

## Durumlar

`trialing | active | grace | expired | exempt`. Etkin durum her okumada
`billing_effective_status()` ile hesaplanır (günlük işi beklemez):

- `trial`: `trial_ends_at` geçtiyse `expired`.
- ücretli: `current_period_ends_at` gelecekteyse (ya da null) `active`;
  geçtiyse `grace_ends_at`'e kadar (mağazanın grace'i; yoksa yenilenecek bir
  mağaza aboneliği için 3 gün faturalama yeniden denemesi) `grace`; sonra
  `expired`.
- Günlük iş `backend_subscriptions_expire` (03:00 UTC,
  `expire_subscriptions()`, idempotent) saklanan durumu ve eski
  `schools.subscription_status` sütununu eşler (trialing→trial,
  active/exempt→active, grace→past_due, expired→expired). Panelden açılmış
  `expire_trials_job` kaldırıldı.

Var olan faturalı okullar migration anında 14 günlük denemeye başladı; eski
sütunda `active` olanlar `enterprise`/`active` (sınırsız, dönem sonu
`subscription_ends_at`) sayıldı.

## Süresi dolmuş okul salt okunur

`expired` okulun iş tablolarına `authenticated` her yazım
(`backend_subscription_1_writable` trigger'ı, 23 tablo) reddedilir:

```json
{"success": false, "code": "subscription_required",
 "message": "Aboneliğinizin süresi doldu. Devam etmek için bir paket seçin.", "data": null}
```

Exception bloklu RPC'ler bunu kendileri döner (`app_sqlstate_code`: MS402);
bloksuz olanların hatasını `/rpc` kapısı aynı zarfa çevirir. Hesap
fonksiyonları (`create-user`, `update-user`, `create-parent`,
`update-parent`) auth hesabına dokunmadan / davet göndermeden önce sorar
(HTTP 400, aynı `code` ve `message`, `error` = mesaj).

Çalışmaya devam eden: giriş, `get_session_data`, bütün okumalar, hesap
silme (service_role), `delete_school`, `/billing/*`, push token kaydı,
bildirimler, gizlilik onayı (kendi profil satırı), veli uygulaması (rol 8
muaf), ön kayıt bağlantısı. Online ön kayıt formu service_role ile yazar ve
**açık kalır** (sözleşme "reddedilebilir" diyordu; reddedilmedi — veli
başvurusu kaybolmasın, aktarım zaten kapalı).

## Sporcu sınırı

`create_athlete` ve ön kayıt aktarımı (tekli, toplu) canlı sporcu sayısı
`>= athlete_limit` iken reddedilir (`backend_subscription_2_athlete_limit`,
okul başına advisory lock, MS403):

```json
{"success": false, "code": "plan_limit",
 "message": "Paketinizin sporcu sınırına (100) ulaştınız. Daha üst bir pakete geçin."}
```

Aktarım, veli davetleri gitmeden önce `subscription_athlete_capacity_error()`
sorar; toplu aktarımda sınırı aşan kayıtlar tek tek `plan_limit` ile
başarısızlar listesine düşer.

## RPC'ler

### `get_subscription_status()` (authenticated, okulun her personel rolü; veli `forbidden`)

```json
{"success": true, "code": "ok", "message": null, "data": {
  "plan": "standart", "status": "active",
  "trial_ends_at": "…", "current_period_ends_at": "…",
  "athlete_limit": 100, "athlete_count": 37,
  "store": "app_store", "product_id": "mso_standart_monthly", "will_renew": true}}
```

`plan`: `trial|baslangic|standart|profesyonel|kurumsal|enterprise|null`
(null = muaf); `athlete_limit` null = sınırsız; `store`:
`app_store|play_store|null`.

### `get_session_data()`

`school.subscription = {status, plan, athlete_limit, trial_ends_at,
current_period_ends_at}` eklendi; `school.subscription_status` (eski enum)
aynen duruyor. Çevrimdışı önbellek için bu değer sınır değildir; sınır
sunucudadır.

## HTTP uçları

Doğrulama uçları oturum ister (`Authorization: Bearer`, token hataları 401
`PGRST30x`) ve her zaman **HTTP 200 + zarf** döner (`/rpc` gibi). Çağıranın
`school.manage` yetkisi olmalı (genel müdür), yoksa `forbidden`. Başarıda
`data` = `get_subscription_status`'un `data`'sı.

| Uç | Gövde | Notlar |
|---|---|---|
| `POST /billing/apple/verify` | `{signedTransaction}` (StoreKit 2 `Transaction.jwsRepresentation`) | JWS zinciri Apple Root CA - G3'e kadar + ES256; `bundleId` = `APPLE_BUNDLE_ID`; `appAccountToken` = okul id'si (yoksa/başkaysa `validation`); sonra App Store Server API'den en güncel işlem ve yenileme durumu. |
| `POST /billing/google/verify` | `{productId, purchaseToken}` | Play Developer API `purchases.subscriptionsv2.get`; `obfuscatedExternalAccountId` = okul id'si; `PENDING` → `validation`; başarıda satın alma **acknowledge** edilir (3 gün içinde onaylanmayan Play satın alması iade edilir). Gövdedeki `productId` yalnızca bilgi; ürün Play'in yanıtından okunur. |
| `POST /billing/apple/notifications` | App Store Server Notifications V2 `{signedPayload}` | Oturumsuz. İmza zinciri doğrulanır (geçersiz → 400); işlemsiz/TEST bildirimi 200. `REFUND`/`REVOKE` → iptal. Okul: satın almanın bağlı olduğu okul, yoksa `appAccountToken`. |
| `POST /billing/google/rtdn` | Pub/Sub push `{message:{data}}` | Oturumsuz. OIDC (`Authorization: Bearer`, audience `GOOGLE_RTDN_AUDIENCE`, e-posta `GOOGLE_RTDN_SERVICE_ACCOUNT_EMAIL`) ya da `?token=GOOGLE_RTDN_TOKEN`. Bildirim yalnızca tetikleyicidir: durum Play API'den yeniden okunur. 204 = işlendi; 503 = geçici hata (Pub/Sub yeniden dener); 401 = yetkisiz. |

Hatalar: `validation` (imza, paket, hesap token'ı, bilinmeyen ürün/token),
`forbidden`, `conflict` (**aynı satın alma başka bir okula bağlı** —
`billing_purchases (store, purchase_key)` tekil; Apple anahtarı
`originalTransactionId`, Google `purchaseToken`), `internal` (mağaza ayarı
eksik ya da mağaza cevap vermedi; açıklayıcı log yazılır, API çalışmaya
devam eder).

Eski bir aboneliğin bildirimi daha geç biten geçerli aboneliği ezmez; elle
verilmiş muafiyete ve süren enterprise'a mağaza dokunmaz.

**Android'de paket değişikliği.** İstemci yeni paketi eski aboneliğin
yerine alır (`ReplacementMode`); Play yeni bir `purchaseToken` verir ve
yanıtta `linkedPurchaseToken` eskisini gösterir. Doğrulama ve RTDN, yeni
satın almayı uygulamadan önce aynı işlemde aynı okulun eski satın almasını
kapatır (`BillingRepository.supersede`: iptal, şimdi biter). Yoksa daha geç
biten eski abonelik (ör. yıllıktan aylığa) yenisini yukarıdaki kuralla
gölgede bırakırdı. iOS'ta grup içi değişiklik aynı `originalTransactionId`
ile gelir, ek bir şey gerekmez.

İstemci kuralı: satın almayı başlatırken **Apple'da
`appAccountToken = UUID(okul id)`, Google'da
`setObfuscatedAccountId(okul id)`** verilmeli; satın alma bittiğinde
doğrulama ucunu çağırıp yanıttaki durumu göstermeli, sonra işlemi
bitirmeli (`transaction.finish()` / Google'da sunucu acknowledge eder).

## Kurulum

### Ortam (`.env`, Coolify)

| Anahtar | |
|---|---|
| `APPLE_ISSUER_ID`, `APPLE_KEY_ID`, `APPLE_PRIVATE_KEY` | App Store Connect → Users and Access → Integrations → **In-App Purchase** anahtarı (.p8 içeriği; tek satırda `\n` kaçışı olabilir) |
| `APPLE_BUNDLE_ID` | `com.abdullahtutun.mobilsporokulu` (varsayılan) |
| `GOOGLE_PLAY_SERVICE_ACCOUNT` | servis hesabı JSON'u, tek satır |
| `GOOGLE_PLAY_PACKAGE` | `com.abdullahtutun.mobilsporokulu` (varsayılan) |
| `GOOGLE_RTDN_AUDIENCE`, `GOOGLE_RTDN_SERVICE_ACCOUNT_EMAIL` | Pub/Sub push aboneliğinin OIDC ayarları (önerilen) |
| `GOOGLE_RTDN_TOKEN` | OIDC yerine/yanında push URL'sinin `?token=` sırrı |

### App Store Connect

1. Uygulama (Mobil Spor Okulu) → Monetization → **Subscriptions** → abonelik
   grubu `mso_school_plan`; içine sekiz auto-renewable abonelik, ürün
   kimlikleri yukarıdaki tablo (süre 1 ay / 1 yıl). Seviyeler
   (level): kurumsal en üst, başlangıç en alt — grup içinde yükseltme /
   düşürme Apple tarafından yönetilir.
2. Fiyatlar Türkiye için tablodaki tutarlar; Paid Apps sözleşmesi, vergi ve
   banka bilgileri tamam olmalı.
3. App Information → **App Store Server Notifications**: Production ve
   Sandbox URL'si `https://api.mobilsporokulu.com/billing/apple/notifications`,
   sürüm **Version 2**.
4. Users and Access → Integrations → In-App Purchase → anahtar üret; issuer
   id, key id ve .p8'i ortama yaz.
5. Uygulama içinde 14 günlük ücretsiz deneme **mağaza teklifi olarak
   tanımlanmaz**: deneme sunucuda, kartsızdır.

### Google Play Console

1. Monetize → Products → **Subscriptions**: sekiz abonelik, kimlikler
   tablodaki gibi, her birinde tek temel plan (aylık / yıllık otomatik
   yenilenen). (Alternatif: dört abonelik `mso_<paket>` + temel planlar
   `monthly` / `yearly`; sunucu `<abonelik>_<basePlanId>`'yi de tanır.)
   Grace period (ör. 3 gün) ve account hold açık kalabilir.
2. Google Cloud'da bir servis hesabı; Play Console → Users and permissions →
   bu hesaba uygulama için "View financial data" ve "Manage orders and
   subscriptions". JSON anahtarını `GOOGLE_PLAY_SERVICE_ACCOUNT`'a yaz.
   Google Play Android Developer API projede etkin olmalı.
3. **RTDN**: Pub/Sub'da bir topic (ör. `play-rtdn`),
   `google-play-developer-notifications@system.gserviceaccount.com`'a
   Publisher rolü; Play Console → Monetization setup → Real-time developer
   notifications → topic adı. Topic'e **push** aboneliği:
   endpoint `https://api.mobilsporokulu.com/billing/google/rtdn`,
   "Enable authentication" ile bir servis hesabı (e-postası →
   `GOOGLE_RTDN_SERVICE_ACCOUNT_EMAIL`) ve audience (→
   `GOOGLE_RTDN_AUDIENCE`, ör. endpoint URL'si). OIDC kullanılamıyorsa
   endpoint'e `?token=<uzun rastgele>` ekleyip `GOOGLE_RTDN_TOKEN`'a yaz.
4. License testing hesaplarıyla test satın alması; `testPurchase` olan
   satın almalar `environment = 'test'` kaydedilir.

### Kontrol

```sql
select * from public.school_subscriptions where school_id = '<okul>';
select store, purchase_key, product_id, expires_at, will_renew, revoked, environment
  from public.billing_purchases where school_id = '<okul>';
```

## Testler

`test/billing.e2e-spec.ts` (gerçek Postgres; Apple JWS'leri openssl ile
kurulan test zinciriyle, mağazalar `BILLING_FETCH` ile sahte),
`src/billing/*.spec.ts` (JWS doğrulaması, mağaza yanıtlarının çevrimi),
`test/pre-registration.e2e-spec.ts` (site-lead `enterprise_quote`).
