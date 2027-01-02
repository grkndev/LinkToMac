# QUIC veri düzlemi: aşama aşama uygulama planı

> **Durum (2026-11-19):** **Faz 0 tamamlandı** (ölçümler 0.1–0.11, kapı kararları 0.12, spike arşivi ve regresyon 0.13; sonuç: `2026-11-14-quic-faz0-sonuclar.md`); kalıcı parçalar `feat/quic-foundation` dalında, spike kodu `archive/quic-faz0` etiketinde; Faz 1'e başlanabilir. Plan netleştirmeleri onaylandı (sondaki "Onaylanan plan kararları"). Kaynak: Claude Docs "Link To Mac — QUIC geçiş ve uygulama planı"
> (rev 140). Bu dosya o planın uygulanabilir, aşamalara bölünmüş hâli. Çalışma kuralları kökteki
> [`CLAUDE.md`](../../CLAUDE.md) ▸ "QUIC veri düzlemi: plan tabanlı çalışma" bölümünde; **her aşamada uygulanır.**

## Nasıl okunur, kutucuklar

- `## [ ] Faz N` = faz, `### [ ] N.M` = aşama. `[ ]` = bitmedi, `[x]` = bitti **ve testleri geçti**.
- Aşama bitince kendi kutucuğu, faz bitince (faz genel testi geçince) faz başlığındaki kutucuk `[x]` yapılır.
- Her aşama şu başlıkları taşır: **Amaç · Yapılacaklar · Dosyalar · Testler (beklenen sonuç) · Bitti ölçütü.**
  Aşama, işi yapmak için gereken her ayrıntıyı kendi içinde barındırır; başka aşamaya yalnız bağımlılık için atıf yapar.
- **Okuma kuralı:** `[x]` olan aşamalar yalnız başlıklarıyla okunur. Başlanmamış aşamalardan yalnız sıradaki ayrıntılı
  okunur, sonrakilere bakılmaz.
- Plan dışına çıkmak yalnız kullanıcı onayıyla olur; onaydan sonra önce ilgili aşama bu dosyada yeniden yazılır.

## Referans: hedef ve mimari (bir kez okunur)

**Hedef.** Mevcut WebSocket katmanı (relay + LAN-direct) kontrol düzlemi olarak aynen kalır. QUIC yalnız LAN'da ağır veri
taşıyan ek bir veri düzlemidir: büyük dosya, ekran, ses, kamera, mikrofon. QUIC oturumu mevcut E2E şifreli kanaldan giden
bir `cmd` ile açılır; ikinci pairing, QR ya da mDNS yoktur. Relay kalıcıdır.

**Kapsam dışı.** Yeni özellikler shell UID kullanmaz (mevcut ClipboardAgent aynen kalır). Kontrol düzlemi protobuf'a
taşınmaz. Ertelenenler: arama sesini Mac'e taşımak (Bluetooth HFP), LAN dışında ekran yansıtma, Samsung'da arama
bildirimini gönderen paketin doğrulanması (Faz 7'ye başlarken).

**Başarı kriterleri (S24 Ultra ↔ MacBook Air M4).** Dosya: LAN'da boyut sınırı yok, resume, Files ekranı ve geçmiş aynen
(LAN: QUIC, relay: mevcut WS yolu ve 1 GiB sınırı). Ekran: 1080p 60 fps, uçtan uca ≤ 120 ms (yalnız LAN). Ses: ≤ 150 ms,
%2 kayıpta duyulur kopma yok (yalnız LAN). Kamera/mikrofon: Mac'te sistem cihazı olarak görünür (yalnız LAN). Arama:
başlat/cevapla/kapat, ses telefonda (LAN + relay). Mevcut özellikler değişmez. Gecikme hedefleri Faz 0 ölçümlerinden sonra **değişmedi** (0.12): kodlama payı medyanda ~%18 (22 ms), telefonda s-60 p99 11,9 ms; ses hedefi DATAGRAM'ın ses + video birlikte yük altındaki ölçümüne bağlı, Faz 4'te doğrulanır.

**Oturum açılışı.** Bir taraf `cmd` ile `q.req {kind: cast|file|audio|cam, sid}` gönderir. Aktif link LAN-direct değilse
istek reddedilir (1 GiB'a kadar dosya WS'ye düşer, daha büyüğü LAN'ı bekler, medya "aynı Wi-Fi gerekli" der). Mac UDP
dinleyicisini açar (Mac isteyen taraf ise önce telefon kullanıcı onayıyla `q.accept` gönderir; telefon isteyen taraf ise Mac doğrudan devam eder; varsayılan port 53125), Keychain'deki kalıcı self-signed kimlikle `q.offer {sid, port, fp, tok}` döner. IP
gönderilmez; telefon LAN-direct bağlantısının adresini kullanır. Telefon bağlanır, sertifikayı `fp` ile doğrular, ilk
stream'de `tok`'u gönderir. Oturum bitince ya da 30 sn boşta kalınca bağlantı ve dinleyici kapanır. Güven mevcut E2E
kanaldan gelir (ChaCha20-Poly1305 + AAD + ±120 sn tazelik + nonce cache); QUIC verisini TLS 1.3 şifreler.

**Uygulama.** Mac: Network.framework `NWProtocolQUIC` (`NWConnectionGroup`, `sec_protocol_options`), yeni bağımlılık yok.
Android: Rust `quinn`, JNI ile `selfadb` modülüne bağlı. Yedek: Network.framework ↔ quinn uyumu tutmazsa Mac'te de quinn +
uniffi. Network.framework kısıtları (Apple DTS forum yanıtları): QUIC stream önceliği yok (thread 766697); istatistik
olarak yalnız RTT ve yeniden iletilen bayt (cwnd yok); Swift API'sinde DATAGRAM'ı engelleyen bir hata bildirildi (r.
149070093, thread 780379); her stream ayrı bir `NWConnection`. Son üçü Faz 0'da ölçülür.

**Kanallar.** Her veri stream'i ilk varint ile tipini bildirir: `0x01` dosya (bidi), `0x02` ekran (uni), `0x03` kamera (uni). Keyframe isteği, bitrate
ve oturum sonu için tek bir bidi oturum stream'i vardır. Ses taşıması Faz 0 sonucuna göre seçilir (Faz 4). Network.framework bulguları (0.3): Mac bağlantıyı karşı tarafa kapattıramaz (sonlandırma ve reddetme protokol içinde, 1.6/3.2); Mac'in başlattığı stream'lerde çerçevenin boş stream'i vardır (2.2). **Pil:** oturum
yokken QUIC bağlantısı yok, WS'nin 50 sn ping'i değişmez; oturum boyunca keep-alive 5 sn. **RN sınırı:** RN yalnız UI ve
olayları görür; medya ve dosya baytları Kotlin ↔ Rust arasında kalır.

**Yerleşim.** Mac: `mac/Sources/LinkToMac/Quic/`. Android: `selfadb` modülünde `quic/` Kotlin paketi, Rust crate'i
`mobile/native-src/quic-core/` (mevcut `clipboard-agent/` düzenine uyar; karar 0.1'de netleşir). Vektörler:
`protocol-vectors/`. Faz 0 sonuç kaydı: `docs/plans/2026-11-14-quic-faz0-sonuclar.md`.

**Test komutları (her aşamada ilgili olanlar çalışır).**

| Bileşen | Komut |
|---|---|
| Mac | `cd mac && xcodegen generate && xcodebuild -project LinkToMac.xcodeproj -scheme LinkToMac -destination 'platform=macOS' test` |
| Android JVM | `cd mobile/android && ./gradlew :selfadb:testDebugUnitTest` |
| Mobil JS | `cd mobile && bun run lint && npx tsc --noEmit && bun run test` |
| Rust çekirdek | `cd mobile/native-src/quic-core && cargo test && cargo clippy -- -D warnings` |
| Relay (yalnız dokunulursa) | `cd server && npm run typecheck`, `npm run dev` açıkken `npm run smoke` |
| Cihaz | S24 dev client: `cd mobile && bun run android`; Mac: Xcode Run |

**Faz sırası.** 0 Spike'lar (S–M) → 1 QUIC iskeleti ve iki yönlü `cmd` (M) → 2 LAN'da sınırsız dosya (M) → 2b Hotspot'ta doğrudan bağlantı (S–M) → 3 Ekran
yansıtma (L) → 4 Android sesi (M) → 5 Sanal kamera 5a + mikrofon 5b (L + L) → 6 Sağlamlaştırma (S–M) → 7 Mac'ten arama
kontrolü (S–M). Faz 1, QUIC kullanan tüm fazlardan (2–5) ve `cmd` kullanan Faz 7'den önce gelir. Faz 4, Faz 3'ün
MediaProjection oturumunu kullanır. 5a Faz 3'e, 5b Faz 4'e dayanır. Faz 7 yalnız Faz 1'e bağlıdır.

---

## [x] Faz 0 — Spike'lar ve karar kapıları

En riskli varsayımlar, mimarinin üzerine inşa edilmeden önce çalışan kodla doğrulanır. Büyüklük: **S–M**. Spike kodu
atılabilirdi ve **`archive/quic-faz0` etiketinde** arşivlendi; ana dala giden (`feat/quic-foundation`, 0.13) **ölçüm sonuçları** (sonuç dosyası ve ham veri) ile üretim
kalitesindeki parçalardır: `quic-core` crate'i, `QuicCore.kt`, 0.2'nin kimliği ve DER yazıcısı (Faz 1.6'ya taşınır), `DelayRateController`. Her aşamanın sonucu `docs/plans/2026-11-14-quic-faz0-sonuclar.md` dosyasına tarih,
cihaz/macOS/Android sürümü ve ham sayılarla yazılır.

### [x] 0.1 Android: quinn build zinciri (cargo-ndk + JNI "ping")

**Amaç.** quinn'i arm64-v8a için derleyip `selfadb` modülünden çağırabildiğimizi göstermek; sonraki tüm Android spike'larının
ve Faz 1.7'nin zemini. Ağ trafiği yok; yalnız "derlenir, paketlenir, cihazda yüklenir ve çağrılır" kanıtı.

**Kararlar (kullanıcı onaylı, 2026-11-14).** `libquic_core.so` **commit edilmez**; `build-so.sh` ile üretilir (`jniLibs/` ve cargo
`target/` gitignore'a girer). Gradle eksik `.so` için **uyarı** basar, derlemeyi başarısız yapmaz (Rust'sız dev client derlenebilsin;
QUIC o derlemede yok sayılır). Spike kodu `spike/quic-faz0` dalında çalışılır. Release almadan önce `build-so.sh` çalıştırılır.

**Yapılacaklar.**
1. `rustup target add aarch64-linux-android`, `cargo install cargo-ndk --locked`. NDK sürümü Gradle'ınkiyle aynı olmalı:
   `node_modules/react-native/gradle/libs.versions.toml` içindeki `ndkVersion` (27.1.12297006); `build-so.sh` bunu oradan okur ve
   `ANDROID_NDK_HOME`'u ayarlar. Sürümler sonuç dosyasına yazılır.
2. Crate: `mobile/native-src/quic-core/` (mevcut `clipboard-agent/` düzenine uyar). `crate-type = ["cdylib", "rlib"]`; bağımlılıklar:
   `quinn` (`default-features = false`, `runtime-tokio` + `rustls-ring`; **`aws-lc-rs` kullanılmaz**, NDK'da cmake/NASM ister),
   `rustls` (ring, quinn'in sürümüyle aynı), `tokio` (`rt`, `net`, `time`), `jni`, `sha2`, `subtle`. Release profili: `lto = "thin"`,
   `codegen-units = 1`, `strip = true`, `panic = "unwind"` (JNI sınırında `catch_unwind`). `Cargo.lock` commit edilir.
3. `src/lib.rs`: `pub fn ping() -> String` ("pong quic-core <sürüm> quinn <sürüm>"); **`pub fn probe() -> Result<String, String>`**:
   tokio runtime kurup `quinn::Endpoint::client` ile bir UDP soketi açıp kapatır (quinn + ring + tokio'nun cihazda gerçekten
   çalıştığını kanıtlar; hata metni adres/port içermez). JNI girişleri `Java_expo_modules_selfadb_quic_QuicCore_nativePing` ve
   `..._nativeProbe` (`extern "system"`, `catch_unwind` ile sarılı).
4. `build-so.sh` (`build-dex.sh` biçimi, tek komut): ön kontroller (`cargo`, `cargo-ndk`, `aarch64-linux-android` hedefi), `cargo ndk
   -t arm64-v8a --platform 30 -o ../../modules/selfadb/android/src/main/jniLibs build --release` (`--platform 30` = minSdk; **minSdk
   artık dört yerde eşleşmeli**), bitişte `.so` boyutu ve `llvm-nm -D` ile iki JNI sembolünün doğrulanması.
5. Kotlin: `.../selfadb/quic/QuicCore.kt` (saf `object`): `isAvailable()` (lazy `System.loadLibrary("quic_core")`,
   `UnsatisfiedLinkError` yakalanır → `false`), `ping()`/`probe()` (`String?`), `@JvmStatic private external` yerel girişler.
   Geçici debug çağrısı: `SelfAdbModule`'de yalnız `FLAG_DEBUGGABLE` derlemede `quicPing`; JS tarafında `__DEV__` Settings ▸ Developer
   altında geçici "QUIC core ping" satırı.
6. **`abiFilters` eklenmez** (önceki taslağın aksine): kütüphane modüllerinde `ndk.abiFilters` etkisizdir, filtre uygulama düzeyindedir
   ve oraya dokunmak React Native'in tüm ABI'lerini etkilerdi. Yalnız `arm64-v8a/libquic_core.so` üretilir; korumalı yükleme (madde 5)
   x86_64 emülatörde ve `.so`'suz derlemede çökmeyi önler. `checkQuicCoreSo` Gradle görevi `.so` yoksa uyarı basar (`preBuild`'e bağlı).
7. Aynı değişiklikte dokümantasyon: `mobile/CLAUDE.md` (Commands, Layout, minSdk notu, "`.so` commit edilmez").

**Dosyalar.** `mobile/native-src/quic-core/{Cargo.toml,Cargo.lock,src/lib.rs,build-so.sh}`, `.gitignore`,
`mobile/modules/selfadb/android/build.gradle`, `.../quic/QuicCore.kt`, `.../SelfAdbModule.kt` (debug), `modules/selfadb/src/SelfAdb.ts`,
`mobile/src/app/settings.tsx` (geçici), `.../src/test/.../QuicCoreFallbackTest.kt`, `docs/plans/2026-11-14-quic-faz0-sonuclar.md`.
**Kalıcı olanlar** (Faz 1.7'nin temeli, spike dalıyla ana dala alınır): crate iskeleti, `build-so.sh`, `QuicCore.kt`, Gradle uyarısı,
`.gitignore` satırları. **Atılabilir olanlar:** `quicPing` AsyncFunction'ı ve Settings'teki geçici satır.

**Testler (beklenen sonuç).**
- `.so` yokken `./gradlew :selfadb:checkQuicCoreSo` uyarı basar ve başarılı olur.
- `cargo test` geçer (`ping` ve `probe` birim testleri); `cargo clippy -- -D warnings` temiz.
- `./build-so.sh` hatasız biter; `.so` oluşur; `llvm-nm -D` iki JNI sembolünü gösterir; boyut ve sürümler sonuç dosyasında.
- `./gradlew :selfadb:testDebugUnitTest` yeşil (`QuicCoreFallbackTest`: JVM'de yerel kütüphane yok → `isAvailable() == false`,
  `ping()`/`probe()` `null`, istisna yok).
- Debug APK'da `unzip -l` ile `lib/arm64-v8a/libquic_core.so` görülür.
- S24 dev client'ta "QUIC core ping" **"pong quic-core ... quinn ..." ve "probe ok"** gösterir (çökme ve `UnsatisfiedLinkError` yok).
  Cihaz yoksa bu adım beklemede kalır, aşama `[x]` olmaz.
- `bun run lint`, `npx tsc --noEmit`, `bun run test` temiz; mevcut özellikler regresyonsuz.

**Bitti ölçütü.** S24'te JNI üzerinden Rust fonksiyonu çalışıyor (`ping` + `probe`); build komutu, NDK/sürüm bilgisi ve `.so` kararı yazılı.

### [x] 0.2 Mac: kalıcı kimlik (P-256 + elle DER self-signed + SecIdentity)

**Amaç.** Network.framework sunucusunun ihtiyaç duyduğu `SecIdentity`'yi, yeni bağımlılık eklemeden üretebildiğimizi göstermek.
macOS'ta X.509 üretmek için public API yok (yalnız ayrıştırma var) ve `SecIdentity` anahtarın Keychain'de olmasını ister.
TLS/ağ yok; kimlik 0.3 (interop) ve Faz 1.6'da (`QuicListener`) kullanılacak.

**Yapılacaklar.**
1. `mac/Sources/LinkToMac/Quic/DERWriter.swift` (kalıcı kod; spike dalında başlar, Faz 1.6'ya taşınır): `enum DER` (uzunluk, INTEGER,
   OID, UTF8String, UTCTime, BIT STRING, SET/SEQUENCE, `[n] EXPLICIT`) ve `enum SelfSignedCertificate` (`tbs`, `make`). **Sertifika yapımı
   Keychain'den ayrıdır:** imza bir kapanışla (`sign: (Data) throws -> Data`) verilir, böylece CryptoKit ya da kalıcı olmayan `SecKey`
   ile hermetik test edilir.
2. `mac/Sources/LinkToMac/Quic/QuicIdentity.swift`: anahtar, Keychain, kimlik, parmak izi. Anahtar: `SecKeyCreateRandomKey` ile P-256,
   Keychain'de kalıcı (`kSecAttrIsPermanent`), etiket `dev.grkn.LinkToMac/quic-identity`.
3. Sertifika (elle DER): TBSCertificate (v3, rastgele pozitif 16 bayt seri numarası, imza algoritması ecdsa-with-SHA256 (parametre yok),
   issuer = subject `CN=LinkToMac`, geçerlilik now−1 gün … +10 yıl, SPKI = `SecKeyCopyExternalRepresentation` çıktısı (X9.63 nokta)
   id-ecPublicKey + prime256v1 OID ile sarılmış, uzantı yok). İmza: `SecKeyCreateSignature(.ecdsaSignatureMessageX962SHA256)`
   (çıktı zaten DER ECDSA-Sig-Value). `swift-certificates` **eklenmez**.
4. `SecCertificateCreateWithData` → `SecItemAdd` → `SecIdentity` geri okuma. **Bulgu (2026-11-14, testlerle bulundu, kullanıcı onaylı):** macOS dosya tabanlı
   keychain'de sertifikanın etiketi konu CN'inden türetilir (`kSecAttrLabel` yok sayılır) ve `kSecClassIdentity` sorgusu etiketi hiç dikkate almaz
   (keychain'deki ilk kimliği, örn. bir Apple Development sertifikasını döndürür; QUIC kimliği sanılırdı). Bu yüzden arama: özel anahtar
   `kSecAttrApplicationTag` ile bulunur, onun public-key hash'iyle (`kSecAttrApplicationLabel` = `kSecAttrPublicKeyHash`) sertifika bulunur,
   `SecIdentityCreateWithCertificate` kimliği kurar. CN `LinkToMac` kalır.
5. Parmak izi: sertifika DER'inin SHA-256'sı (küçük harf hex, 64 karakter).
6. İlk açılışta bir kez üretilir; sonraki açılışlarda yüklenir (yeniden üretilmez). `loadOrCreate` kilit altında (çift üretim yarışı yok);
   anahtar var ama sertifika yok (ya da tersi) → artıklar silinip temiz üretilir. Anahtarı olmayan artık sertifikalar (CN'e göre bulunur, kimliğe dönüşemeyenler) temizlenir. API: `loadOrCreate(label:commonName:now:)`, `load(label:)`,
   `reset(label:commonName:)` (Unpair için hazırlanır; bağlantısı Faz 1.6/6.9).
7. Hardened runtime altında (`codesign --options runtime`, atılabilir bir CLI ile) kimlik üretimi ve okuma denenir; sonuç sonuç dosyasına.
8. Rust çaprazı: fixture üretici (`mac/scripts/gen-quic-cert-fixture/main.swift`) ile `mac-cert.der` + `mac-cert.sha256`; Rust'ta
   `x509-parser` (dev-dependency) ile ayrıştırma testi ve **Swift (CryptoKit) ↔ Rust (sha2) parmak izi eşitliği**.

**Dosyalar.** `mac/Sources/LinkToMac/Quic/{DERWriter,QuicIdentity}.swift`, `mac/Tests/{DERWriterTests,QuicIdentityTests}.swift`,
`mac/project.yml` (test hedefine iki kaynak), `mac/scripts/gen-quic-cert-fixture/main.swift`,
`mobile/native-src/quic-core/{Cargo.toml (dev-dependency), tests/mac_cert.rs, tests/fixtures/{mac-cert.der,mac-cert.sha256,README.md}}`.

**Testler (beklenen sonuç).**
- `DERWriterTests`: uzunluk biçimleri (0, 127, 128, 255, 256, 65535), INTEGER kuralları, OID kodlamaları, UTCTime, BIT STRING, `[0] EXPLICIT`.
  **Sabit vektör:** ECDSA imzası rastgele olduğu için tam sertifika sabitlenemez; **imzasız TBSCertificate** sabit girdilerle (RFC 6979
  A.2.5 P-256 genel noktası, sabit seri ve zamanlar) sabitlenir. Beklenen hex, kendi yazıcımızdan değil **`openssl asn1parse -genconf`**
  (bağımsız kodlayıcı) ile üretilir.
- Sertifika yapısı (Keychain'siz): `SecCertificateCreateWithData` nil değil; `SecCertificateCopySubjectSummary == "LinkToMac"`; issuer == subject;
  seri 16 bayt ve pozitif; imza `SecKeyVerifySignature` ile doğrulanır, yanlış imza reddedilir; parmak izi 64 küçük hex ve CryptoKit SHA-256 ile eşit;
  geçersiz genel anahtar `throws`.
- `QuicIdentityTests` (benzersiz etiket **ve benzersiz CN** + `defer reset`; testler gerçek login keychain'e yazar, bu yüzden hem birbirinden hem gerçek kimlikten
  yalıtılır ve sonunda `security find-certificate -a -c LinkToMac` artık göstermemelidir): ikinci çağrı aynı kimliği/parmak izini döner (etiketle tam 1 sertifika + 1 anahtar);
  `SecIdentityCopyCertificate` DER'i eşit; `SecIdentityCopyPrivateKey` ile imzalanan veri sertifika anahtarıyla doğrulanır; `load` hiç üretmez;
  `reset` ikisini de siler; yarım artık onarılır; eşzamanlı iki çağrı tek kimlik üretir.
- Tüm Mac paketi (`xcodegen generate` + `xcodebuild … test`) yeşil; uygulama hedefi Swift 6 strict concurrency ile derlenir.
- `openssl x509 -inform DER` ve `openssl verify` ile fixture bağımsız ayrıştırılır (v3, CN=LinkToMac, ecdsa-with-SHA256, prime256v1, kendi kendine OK).
- Rust: `cargo test` ve `cargo clippy --all-targets -- -D warnings`: `x509-parser` ile ayrışır, imza doğrulanır, sha2 parmak izi `mac-cert.sha256` ile eşit.
- Hardened runtime altında üretim/okuma hatasız (elle, sonuç kaydı); Keychain izin istemi çıkarsa not edilir.

**Bilinen risk.** Ad-hoc imzalı Debug derlemeleri her yeniden derlemede cdhash değiştirdiğinden dosya tabanlı Keychain, eski anahtarı kullanırken
ACL izin istemi çıkarabilir (Developer ID'li release'te kod gereksinimi sabit). Gözlenirse sonuç dosyasına yazılır. Sertifika süresi dolunca yenileme
(10 yıllık) bu aşamanın dışında (Faz 6.9).

**Bitti ölçütü.** Mac, ilk açılışta kalıcı P-256 kimlik üretip Keychain'den `SecIdentity` olarak okuyabiliyor; Rust bu sertifikayı ayrıştırabiliyor
ve parmak izi iki dilde aynı.

### [x] 0.3 Interop: Network.framework QUIC sunucusu ↔ quinn istemcisi

**Amaç.** Planın en büyük teknik riskini ölçmek: Mac'te `NWProtocolQUIC` sunucusu, quinn istemcisiyle `fp` doğrulamalı bağlantı,
çoklu uni stream ve bidi stream. **Başarısızlık da geçerli bir sonuçtur:** kapı geçmezse 0.12'de yedek plana (Mac'te quinn + uniffi)
geçilir; bu aşamada Network.framework "düzeltilmeye çalışılmaz", yalnız ölçülüp kaydedilir.

**Kararlar (kullanıcı onaylı, 2026-11-14).**
- Network.framework'ün SDK'sında iki QUIC API'si var: klasik (`NWProtocolQUIC.Options`, `NWListener.newConnectionGroupHandler` →
  `NWConnectionGroup.newConnectionHandler`) ve macOS 26+ yeni API'si (`QUIC`, `QUICStream`). Dağıtım hedefimiz macOS 14 → **klasik API**.
- Rust istemci `quic-core` crate'inde: kalıcı **`src/pin.rs`** (parmak izi sabitleyen `ServerCertVerifier` + `client_config`, birim testli;
  Faz 1.7'nin temeli) ve atılabilir **`examples/interop_client.rs`**. Aynı kaynak Mac'te (host) ve telefonda (cargo-ndk ile arm64 ikili,
  `adb push` + `adb shell`; UI gerekmez) çalışır. Mac sunucusu `spikes/quic/mac-server/`, orkestrasyon `spikes/quic/run-interop.sh`.
- Swift sunucu `swiftc` ile derlenir (`QuicIdentity.swift` + `DERWriter.swift` + `main.swift`), spike için Swift 5 dil modu. **Spike kimliği
  tek kullanımlık:** kendi etiketi/CN'iyle sıfırdan üretilir, çıkışta silinir; gerçek `quic-identity` öğesine dokunulmaz.
- **Ek senaryolar:** (f) sunucu başlatan bidi stream (Faz 2: Mac → telefon dosya gönderimi Mac'in stream açmasını ister); (g) yanlış `tok`
  → sunucu bağlantıyı kapatır (Faz 1.6 davranışı).

**Spike protokolü (yalnız bu aşamaya ait; kalıcı biçim Faz 1'de vektörle sabitlenir).** ALPN `ltm/1`, TLS 1.3. İstemci oturum bidi
stream'i açıp 32 bayt `tok` yazar, sunucu `OK\n` döner. Sonra: **(c)** 3 × uni stream, her biri `0x01 ‖ u32 BE indeks ‖ 1 MiB` (indekse
tohumlu deterministik içerik); sunucu FIN'e kadar okur, SHA-256'yı oturum stream'inde `U <indeks> <sha256>` olarak bildirir, istemci
karşılaştırır. **(d)** bidi echo: `0x7E ‖ 64 KiB`, FIN; sunucu aynen geri yazar; ≤ 5 sn. **(f)** istemci istek yazınca sunucu bidi stream
açıp 16 KiB yazar; quinn `accept_bi` ile okuyup yansıtır. **(b)** yanlış `fp`: el sıkışma ≤ 5 sn'de reddedilmeli, sunucu çökmemeli.
**(e)** tuhaflıklar (gözlem): ilk stream'in gruba ait olması, grup başına tek stream yönü ayarı, `streamID`/yön metadata, uni stream'lerin
hangi handler'dan geldiği, istemci `RESET_STREAM`'inin sunucuda görünümü. İstemci çıktısı: `RESULT <ad> PASS|FAIL <ayrıntı> <ms>`.

**Yapılacaklar.**
1. `quic-core/src/pin.rs` (TDD): `fingerprint_hex`, `PinnedFingerprintVerifier` (yalnız `SHA-256(uç sertifika DER) == fp`, sabit zamanlı
   karşılaştırma; imza doğrulamasını ring sağlayıcısına devreder; yalnız TLS 1.3), `client_config(fp, alpn)` (keep-alive 5 sn, idle 30 sn).
2. `examples/interop_client.rs`: `--addr --fp --tok --scenario all|wrong-fp|wrong-tok`, sunucu adı `link-to-mac`.
3. `spikes/quic/mac-server/main.swift`: `NWProtocolQUIC.Options(alpn:)`, `sec_identity_create` + `sec_protocol_options_set_local_identity`,
   `sec_protocol_options_set_min_tls_protocol_version(.TLSv13)`, cömert `initialMaxStreams*`/`initialMaxStreamData*`, `NWListener` UDP 53125,
   `newConnectionGroupHandler` → `group.newConnectionHandler`; stream metadata loglanır; `FP <hex>` ve `PORT <n>` stdout'a yazılır.
4. `spikes/quic/run-interop.sh`: sunucuyu derle/başlat, istemciyi Mac localhost, Mac LAN IP'si ve telefondan (arm64 ikili) çalıştır, sonuç
   tablosu bas; `trap` ile sunucuyu öldür, kimliği sil, telefondaki ikiliyi kaldır.
5. Sonuçlar `docs/plans/2026-11-14-quic-faz0-sonuclar.md` 0.3 bölümüne: senaryo tablosu, numaralı tuhaflıklar, süreler, sürümler, kapı kararı.

**Dosyalar.** `mobile/native-src/quic-core/{src/pin.rs,src/lib.rs,examples/interop_client.rs,tests/pin.rs}`, `spikes/quic/mac-server/main.swift`,
`spikes/quic/run-interop.sh`, yerel `mobile/CLAUDE.md` (`pin.rs` satırı), sonuç dosyası. **Kalıcı:** `pin.rs` ve testleri. **Atılabilir:**
istemci örneği, Swift sunucu, betik.

**Testler (beklenen sonuç).**
- Rust birim: `fingerprint_hex(mac-cert.der)` = `mac-cert.sha256`; doğrulayıcı eşleşen `fp`'yi kabul eder, tek bit farklıyı reddeder, 32 bayt
  olmayan `fp` yapıcıda reddedilir; Mac sertifikası üzerinde bozuk imzalı `verify_tls13_signature` **`BadSignature`** döner (`BadEncoding`
  değil: elle yazılmış DER rustls/webpki tarafından ayrıştırılabilir). `cargo test` ve `cargo clippy --all-targets -- -D warnings` temiz.
- Senaryolar Mac localhost, Mac LAN IP'si ve telefonda: (a) doğru `fp`+`tok` bağlanır, oturum `OK`; (b) yanlış `fp` ≤ 5 sn'de TLS hatasıyla
  reddedilir, sunucu ayakta; (c) üç stream'in SHA-256'ları gönderilenle eşit; (d) echo bayt eşit, ≤ 5 sn; (f) sunucu başlatan bidi stream
  alınır ve yansıtılır; (g) yanlış `tok` bağlantıyı kapatır; (e) tuhaflıklar numaralı listelenir.
- Temizlik: sunucu süreci yok, spike kimliği silinmiş, gerçek `quic-identity` dokunulmamış, telefonda ikili yok. Mac testleri (142) ve
  `build-so.sh` yeşil kalır.

**Bitti ölçütü.** Kapı "Interop + kalıcı kimlik" için geçti/kaldı kararı ve gerekçesi sonuç dosyasında; senaryo sonuçları üç ortamda kayıtlı.

### [x] 0.4 Mac DATAGRAM (Swift API hatası var mı?)

**Amaç.** Ses için varsayılan taşıma olan QUIC DATAGRAM'ın Mac tarafında kullanılabilir olduğunu doğrulamak.

**Yapılacaklar.**
1. Swift API ile DATAGRAM gönder/al (`maxDatagramFrameSize` ayarı); bildirilen hatayı (r. 149070093) güncel macOS'ta yeniden üret.
2. Hata varsa: aynı target içinde küçük bir C/Obj-C sarmalayıcı (`nw_quic_*` C API'si; kaynak dosyası, üçüncü parti bağımlılık değil).
   `project.yml`'de bridging header/module map eklenir.
3. Telefon → Mac yönünde 60 sn boyunca 50 paket/sn × ~350 bayt, ardından Mac → telefon yönünde aynısı. Paketlerde `seq` vardır.
4. Test edilen macOS sürümü sonuç dosyasına yazılır.

**Dosyalar.** Spike dalı; hata varsa kalıcı olacak sarmalayıcı `mac/Sources/LinkToMac/Quic/QuicDatagramShim.{h,m}`.

**Testler (beklenen sonuç).** Her yönde 3000 paket gönderilir; LAN'da ≥ %99,9'u alınır, `seq` ile sıra/kayıp hesaplanır, yük bütünlüğü doğrulanır.
Geçerse ses DATAGRAM ile gider; geçmezse Faz 4'teki yedek taşımalar devreye girer.

**Bitti ölçütü.** Kapı "Mac'te DATAGRAM" için karar ve (varsa) çalışan sarmalayıcı.

### [x] 0.5 Stream maliyeti (Mac): saniyede 60 ve ~110 gelen uni stream

**Amaç.** "Video frame başına stream" ve "ses kısa stream'lerle" tasarımlarının Mac'te taşınabilir olduğunu ölçmek (her stream ayrı bir `NWConnection`).

**Yapılacaklar.**
1. Android, 5 dk boyunca saniyede 60 uni stream gönderir (her biri ~30 KB; video frame benzeri).
2. Ardından 5 dk boyunca ~110 stream/sn: 60 × ~30 KB + 50 × ~350 B (video + ses birlikte).
3. Mac ölçer: stream açılışından uygulamaya ilk bayt teslimine gecikme (p50/p95/p99), CPU (`top -pid`), bellek büyümesi (nesne sızıntısı).
4. Stream sayısı ve kapanma davranışı (kapanan `NWConnection`'ların serbest bırakılması) gözlenir.
5. **Ölçüm tanımları (2026-11-15'te onaylandı; 1–4'ü somutlaştırır).**
   - *Gecikme:* ortak saat yoktur. Gönderen, stream açılmadan hemen önceki monoton saatini (ns) stream başlığına yazar; Mac ilk baytın uygulamaya teslimini kendi monoton saatiyle damgalar. Gecikme = ham fark − aynı 10 sn'lik pencerenin en küçük ham farkı ("tabanın üstündeki gecikme"; saat ofsetini ve kristal kaymasını atar). Karar bu değer üzerinden verilir; çapraz kontrol olarak oturum başı/sonu NTP tarzı ofset ölçümüyle (30 çift, en düşük RTT, belirsizlik RTT/2) mutlak gecikme noktası tahmini de raporlanır (karar kuralı değildir).
   - *CPU:* sunucu sürecinin `getrusage` farkı, 5 sn örnekleme, tek çekirdek yüzdesi; faz başına ortalama < %25 **ve** örneklerin p95'i < %25. Çapraz kontrol: betikte `top -l 2 -s 1 -pid`.
   - *Bellek:* `phys_footprint`, 5 sn örnekleme, ilk 30 sn ısınma atılır; faz sonu 60 sn ortalaması − ısınma sonrası ilk 60 sn ortalaması ≤ 10 MB ve doğrusal eğim ≤ 2 MB/dk ise "sabit".
   - *Serbest bırakma:* her stream için bir `StreamProbe` nesnesi (`deinit` sayacı); faz boyunca en büyük canlı ≤ 50, faz bitiminden 3 sn sonra canlı ≤ 5. Ayrı 30 sn teşhis koşusu (`--stream-close none`, bitince `cancel()` yok) yalnız bulgudur.
   - *Kayıp:* gönderilen her `seq` tam (FIN'li, uzunluk doğru, gövde baytları örüntüyle eşit) alınmış; eksik/yarım/bozuk/yinelenen = 0.
   - *Ortamlar:* Mac host istemcisi (loopback; Mac'in kendi alım maliyeti) ve telefon (asıl karar koşusu). İkisi aynı eşiklerle değerlendirilir; host geçip telefon yalnız gecikmeden kalırsa neden kanıtıyla yazılır ve karar kullanıcıya sorulur.
   - *Geçersiz koşu:* gönderen hızı tutturamazsa (gönderilen < planlananın %99'u) koşu FAIL (hız tutturulamadı) sayılır.
   - Spike başlığı: `0x53 ‖ phase u8 ‖ kind u8 ('V'|'A') ‖ seq u32 BE ‖ send_ns u64 BE ‖ len u32 BE` + sabit örüntülü gövde (video 30 720 B, ses 350 B); aralıklar 16,67 ms (video) ve 20 ms (ses); fazlar arası 10 sn.

**Testler (beklenen sonuç).** Geçme ölçütü (onaylı eşik): hiç stream kaybı yok, p99 gecikme < 20 ms, bellek 5 dk boyunca sabit,
CPU tek çekirdeğin %25'inin altında. İki ayrı sonuç üretilir: **60 stream/sn** (yalnız video) ve **~110 stream/sn** (video + ses).
Her sonuç hem Mac host hem telefon koşusunda ölçülür; kısa (20 sn) düzenek koşusu ve birim testler (başlık golden, yüzdelik, pencere tabanı, eğim, karar sınırları) gerçek koşudan önce geçmelidir.

**Bitti ölçütü.** İki eşik için ayrı geçti/kaldı; kapı satırı buna göre doldurulur.

### [x] 0.6 Throughput: 10 GB iki yönde

**Amaç.** QUIC dosya yolunun mevcut LAN-direct WS dosya yolundan yavaş olmadığını doğrulamak; darboğaz Network.framework tarafında da olabilir.

**Yapılacaklar.**
1. 10 GB'lık dosya QUIC ile Mac → telefon ve telefon → Mac gönderilir; iki tarafın CPU'su, sürekli hız (Mbps) ve telefonun pil/sıcaklık değişimi kaydedilir.
2. Aynı dosya mevcut LAN-direct WS yoluyla (mevcut `FileSender`/`sendAsFile`) gönderilip hız karşılaştırılır.
3. Düşükse ayar denemeleri: UDP segmentation (GSO/GRO), `SO_RCVBUF/SO_SNDBUF` büyütme, quinn congestion controller (varsayılan Cubic; BBR denemesi).
4. **Ölçüm tanımları (2026-11-15'te onaylandı; 1–3'ü somutlaştırır).**
   - *WS sınırı:* mevcut WS yolunda dosya başına 1 GiB sınırı vardır (`FileFrame.maxTransferBytes`), bu yüzden 10 GB'lık dosya WS ile gönderilemez. **Karşılaştırma 1 GiB'lık dosyayla** yapılır: her yönde QUIC 3 ölçüm ve WS 3 ölçüm, ABABAB sırasıyla, medyanlar karşılaştırılır. **10 GiB** her yönde QUIC ile bir kez koşulur (sürekli hız, CPU, sıcaklık, SHA-256); WS ile 10 GB karşılaştırması yoktur.
   - *Geçme kuralı:* her yönde QUIC medyanı ≥ WS medyanı (eşik değişmez); 3 ölçümün min/max dağılımı raporlanır.
   - *Dosya konumu ve disk (2026-11-15, kullanıcı kararı):* ön kontrolde harici SSD'nin USB 2.0 hızında (480 Mb/s) bağlı olduğu ve yazma hızının ~40 MB/sn olduğu görüldü (dahili diskte yalnız 4,6 GiB boş). Bu yüzden **10 GiB koşularında Mac tarafı diske dokunmaz** (bellek kipi): Mac gönderirken 16 MiB'lık sahte rastgele bir bölgeyi döngüyle yollar ve akarken SHA-256 hesaplar, alırken yalnızca SHA-256 hesaplar; telefon tarafı gerçek disk G/Ç'si ile (`/data/local/tmp/`; `MediaStore` yazma hızı 0.9'da). **1 GiB karşılaştırması** (QUIC ve WS) Mac'in **dahili diskinde**, gerçek disk G/Ç'si ile yapılır (WS yolunun yaptığıyla aynı); her koşudan sonra dosyalar silinir ve boş alan < 2,5 GiB ise koşu başlamaz. Harici SSD hiç kullanılmaz. Dosyalar deterministik üreteçle yerinde üretilir, üretici SHA-256 basar, alıcı akarken SHA-256 hesaplayıp karşılaştırır; WS koşularında alınan dosya `shasum`/`sha256sum` ile doğrulanır. Mac'in 10 GiB'ta diski kullanmaması sonuç dosyasında sınırlama olarak yazılır.
   - *Pil:* telefon USB'de şarj olduğundan pil boşalması ölçülemez; sıcaklık ve pil yüzdesi 10 GiB koşuları öncesi/sonrası kaydedilir, boşalma hakkında sonuç çıkarılmaz (sınırlama sonuç dosyasında).
   - *CPU:* QUIC: Mac sunucu `getrusage`, telefon `/proc/self/stat`; WS: Mac uygulaması `top -l 2 -pid`, telefon uygulaması `/proc/<pid>/stat` (2 sn aralıkla). WS hızı dışarıdan, hedef dosyanın büyümesinden ölçülür (uygulamalar süre kaydetmiyor); WS koşuları LAN-direct olmalıdır (`lsof` ile doğrulanır).
   - *Ek ölçüm:* Mac host (loopback) 1 GiB ve 10 GiB koşusu Network.framework + disk tavanını gösterir.

**Testler (beklenen sonuç).** QUIC ≥ WS hızı, her iki yönde, aynı koşullarda (aynı Wi-Fi, aynı mesafe) en az 3 ölçümün medyanı. Alınan dosyanın SHA-256'sı gönderilenle eşit.

**Bitti ölçütü.** Kapı "10 GB, LAN WS'den yavaş değil" için karar; geçmezse dosya LAN'da WS'de kalır, QUIC yalnız medya için.

### [x] 0.7 Mac QoS: Mac → telefon dosya trafiğini sınırlama

**Amaç.** Network.framework stream önceliği vermediği için Mac → telefon dosya trafiğinin uygulama seviyesinde sınırlanabildiğini ve eş zamanlı telefon → Mac video gecikmesine etkisini ölçmek.

**Yapılacaklar.**
1. Mac'te basit token-bucket hız sınırlayıcı; Mac → telefon dosya gönderimine uygulanır.
2. Eş zamanlı telefon → Mac, 60 fps × ~30 KB video benzeri stream akar.
3. Sınırlayıcı kapalı, %100 ve %50 tahmini bant genişliğinde video frame gecikmesi (p95) ölçülür.
4. **Ölçüm tanımları (2026-11-16'da onaylandı; 1–3'ü somutlaştırır).**
   - *Dilimler ve gecikme:* her koşu tek bağlantıda üç ardışık dilimdir: **20 sn yalnız video (taban) → 60 sn video + Mac → telefon dosya akışı (yük) → 20 sn yalnız video (toparlanma)**. Video sürekli akar, her stream başlığındaki `phase` baytı dilimi taşır. Gecikme = ham fark (varış − gönderim) − **taban diliminin en küçük ham farkı** (tek referans; 0.5'teki pencere tabanı kalıcı gecikmeyi gizleyeceği için burada kullanılmaz). Saat kayması (≈ 2 ms / 100 sn) koşu sonu kalibrasyonuyla raporlanır. **Artış = p95(yük) − p95(taban)**, aynı koşunun içinde; geçme: %50 sınırda 3 koşunun medyanı ≤ 20 ms.
   - *Tahmini bant genişliği (B0):* aynı oturumda, video kapalıyken Mac → telefon dosya akışının sınırsız 30 sn'de ulaştığı hız; sınırlayıcı hızları %100 × B0 ve %50 × B0. B0 her bloğun başında ve sonunda ölçülür, sapma raporlanır (telefon ısınınca düşüyor).
   - *Koşullar:* (A) yalnız video, (B) video + dosya, sınırlayıcı kapalı, (C) %100 × B0, (D) %50 × B0; her biri 3 koşu, sıra her turda döndürülür, koşular arası 30 sn dinlenme.
   - *Parametre taraması:* %50'de burst ∈ {64 KiB, 256 KiB, 1 MiB} × gönderim parçası ∈ {16 KiB, 64 KiB}, ikişer koşu; %50 geçmezse %25 × B0 ve daha küçük burst de denenir. Çıktı: Faz 6.1'e hız payı, burst, parça boyutu, zamanlayıcı yöntemi.
   - *Konum:* sınırlayıcı Mac sunucusunun gönderim pompasında (spike), saf bir `TokenBucket` türü olarak yazılır ve test edilir; Mac dosya akışı bellek kipinde (diske dokunmaz), telefon gerçek dosyaya yazar; bütünlük (SHA-256) bu aşamada kontrol edilmez (0.6'da doğrulandı; akış `BSTOP` ile kesilir). Video gönderen ve dosya alıcı aynı QUIC bağlantısını ve aynı telefon sürecini paylaşır; telefon CPU'su ve sıcaklığı her koşuda kaydedilir.
   - Spike protokolü: `BDOWN … [rate burst sendchunk]`, `BSTOP`, `SPHASE … [ref=<m>]`, istemci senaryosu `qos`.
5. **Yeniden ölçüm (2026-11-17, kullanıcı isteği ve onayı; madde 4'ün ilk ölçümü "KALDI (sınırda, kanıt zayıf)" kaldı, çünkü veri güvenilir değildi).** Sorunlar: gürültü tabanı eşik kadar büyüktü (dosya yokken bile 9 koşunun 2'sinde +25–26 ms "artış"), dilimler eşit uzunlukta değildi (20 sn taban vs 60 sn yük, periyodik sıçramalar uzun dilimde daha çok yakalanıyor), ayar başına yalnız 2–3 karşılaştırma vardı ve koşular farklı zamanlarda ölçüldü. Yeni tasarım madde 4'ün dilim tanımının yerine geçer; eşik (≤ 20 ms) değişmez:
   - *İç içe dilimler:* tek bağlantıda video sürekli; `KAPALI 10 sn → AÇIK-oturma 2 sn → AÇIK 10 sn → KAPALI-oturma 1 sn → KAPALI 10 sn → …`, 8 AÇIK dilim, KAPALI ile başlar ve biter (9 KAPALI + 8 AÇIK, ~3,5 dk/koşu). AÇIK = o koşulun dosya akışı (her döngüde `BDOWN`…`BSTOP`), KAPALI = dosya yok; oturma dilimleri ölçülmez.
   - *Eşleştirilmiş etki:* `etki_i = p95(AÇIK_i) − ortalama(p95(KAPALI_i), p95(KAPALI_{i+1}))`; dilimler eşit uzunlukta (10 sn ≈ 600 örnek), yavaş kayma ve periyodik sıçramalar iki yanın ortalamasıyla iptal olur.
   - *Örnek sayısı:* koşul başına 3 koşu × 8 = 24 eşleştirilmiş etki. Koşullar döndürülür ve iç içe geçer.
   - *Gürültü referansı (sahte yük):* koşul A aynı dilim dizisini dosya akışı olmadan yürütür; etkisi ≈ 0 olmalı (|medyan| ≤ 5 ms), değilse koşu tekrarlanır ve bu raporlanır.
   - *Koşullar:* A sahte yük, B sınırlayıcı kapalı, E1 %50 × B0 (burst 64 KiB / parça 64 KiB), F25 %25 × B0, F10 %10 × B0; hepsi 3 koşu (15 koşu, ~1 saat).
   - *İstatistik ve karar:* her koşul için eşleştirilmiş etkilerin medyanı ve %90 bootstrap güven aralığı (10 000 yeniden örnekleme, sabit tohum), ≤ 20 ms payı. E1 için **GEÇTİ** = aralığın üst sınırı ≤ 20 ms; **KALDI** = medyan > 20 ms (ya da alt sınır > 20 ms); aksi halde **BELİRSİZ** (kullanıcıya sorulur). Her dilimin p95'i ham zaman serisi olarak saklanır.
   - *Ortam:* telefon sabit yerde, 5 GHz, ekran açık, USB'de; bant ya da sinyal bozulursa koşu durdurulur.
   - *B0 tur başına (ölçüm sırasında eklendi):* bant genişliği gün içinde ~2,5 kat oynadığı için (10–25 MB/sn) B0 her turun başında yeniden ölçülür ve o turun sınırlayıcı hızları ona göre ayarlanır. Koşunun başına 5 sn ölçülmeyen ısınma eklendi (yeni bağlantının ilk saniyeleri temsili değil).
   - *Durum (2026-11-17, kullanıcı kararı):* 15 koşunun hepsi geçerli. Sahte yük kapısı **OK** (−1,0 ms); **E1 %50: BELİRSİZ** (medyan 9,1 ms, %90 aralık [4,7; 22,1]); **%25: GEÇTİ** (5,6 ms, [3,0; 12,9]); **%10: GEÇTİ** (3,3 ms, [−0,7; 5,1]); sınırlayıcı kapalı: KALDI (44,7 ms). Sonuçlar olduğu gibi kaydedildi (`2026-11-14-quic-faz0-sonuclar.md` §0.7, ham veri `docs/plans/data/`); **E1 ve sahte yük için en az 3'er ek koşu daha sonra yapılacak, aşama o zamana kadar açık.** Faz 6.1'in %50 / %25 kararı bu tekrara bağlı.
   - *Tanı (2026-11-18):* E1 tekrarında bozulma yeniden üretildi (6 koşunun 2'si); ping + video eşleştirilmiş dilimlerle (sabit mutlak hızlar, sahte yük, 2 tur, bir de AWDL kapalı geçişi) bakıldı. Sonuç: dosya akışı dönüş yolunda ölçülebilir kuyruk oluşturuyor (ping medyanı +3…+22 ms), video aynı anda bozuluyor; etkinin büyüklüğü sabit hızda geçişten geçişe 3–8 kat değişiyor; AWDL kapatmak etkiyi kaldırmıyor. **Sabit yüzdeli/sabit hızlı sınırlayıcı güvenilir değil; sınırlayıcı gecikme sinyaline bağlanmalı (seçenek A).** Ayrıntı: `2026-11-14-quic-faz0-sonuclar.md` §0.7 "Tanı", bulgular 45–51. Sonrası madde 6.

6. **Uyumlu (gecikmeye bağlı) denetleyici (2026-11-18, kullanıcı onayı: sabit sınırlayıcı yerine; ayar turu ve aşamanın kapatılması da onaylı).** Sabit hız ya da "B0'ın %X'i" taşınabilir bir parametre olmadığı için (aynı hız bir oturumda +6 ms, ötekinde +48 ms; kapasite 3 kat oynuyor) Mac → telefon dosya hızı, Mac'e gelen video stream'lerinin gecikmesinden yönetilir. Çekirdek **üretim kalitesinde ve saf** yazıldı: `mac/Sources/LinkToMac/Quic/DelayRateController.swift` + `DelayRateControllerTests` (32 test: her kural, mutasyon kontrolü, akışkan darboğaz simülasyonları). Sinyal: pencere (0,6 sn) medyanı − sakin seviye (30 sn'lik pencere medyanlarının p10'u), `d = Mac varış − telefon damgası` (saat senkronizasyonu gerekmez); eşikler 7 / 3 ms, çarpımsal kesinti ×0,7 / ×0,5 / ×0,35 (7 / 40 / 100 ms), toplamsal artış +1 MB/sn² (dize yakınken +0,3), hız tabanı **2 MB/sn**, ortam payı kuralı (tabandayken yüksek kuyruk ortam sayılır). Ölçülen (ayar turu, kampüs ağı, 9 koşu): video etkisi koşu medyanları −6 / 4 / 14 ms (sabit 7,5 MB/sn: 0 / 3 / 0), ortalama dosya hızı 4,5 MB/sn (sabit 7,5: 6,1; hız 2–13,5 MB/sn arası oynadı), ping artışı +3,9 ms; sahte yük kapısı havuzlu geçti. **Bilinen sınırlar:** uyumun sabit hıza üstünlüğü doğrudan kanıtlanamadı (sabit 7,5 iki oturumdur sorunsuz), tur 3 ortam sıçramasıyla kirlendi, eşikler tek kampüs ağında ayarlı, 30 sn+ süren kesintisiz kuyruk sakin seviye olur ("geç gelen"). Ayrıntı ve ham veri: `2026-11-14-quic-faz0-sonuclar.md` §0.7, bulgular 36–66, `docs/plans/data/`.

**Testler (beklenen sonuç).** %50 sınırda video p95 gecikme artışı ≤ 20 ms (onaylı eşik; yeniden ölçümde karar kuralı madde 5; **madde 6'daki denetleyici bu aşamanın yerine geçen çözümdür, aynı eşik ona uygulandı**). Önerilen sınırlayıcı parametreleri sonuç dosyasına yazılır. Birim testleri (token-bucket sınırları, referans tabanlı gecikme hesabı, dilim zamanlayıcısı, dilim tablosu, eşleştirilmiş etki, güven aralığı) ve loopback düzenek koşusu (sınırlayıcı hedef hızı ± %5'te tutuyor; sahte yük etkisi |medyan| ≤ 2 ms) gerçek koşudan önce geçmelidir.

**Bitti ölçütü.** Faz 6.1 (QoS) için kullanılacak sınırlayıcı parametreleri belirlendi (madde 6: uyumlu denetleyici, parametreleri ve ölçülmüş davranışı sonuç dosyasında; sabit %50 kararı kalktı).

### [x] 0.8 Android: encoder gecikmesi

**Amaç.** Ekran yansıtma hedefinin (≤ 120 ms uçtan uca) encode payını doğrulamak.

**Yapılacaklar.**
1. Test uygulamasında MediaProjection → VirtualDisplay → MediaCodec (H.264 High, Surface girişi, `KEY_LOW_LATENCY=1`, `KEY_PRIORITY=0`), 1080p, 60 fps.
2. Encode süresi = çıkış tamponunun alındığı an (**`System.nanoTime()`**, CLOCK_MONOTONIC) − tamponun `presentationTimeUs`'u (Surface zaman damgası). *(Düzeltme, 0.8 bulgu 68: ilk planda `SystemClock.elapsedRealtimeNanos` yazılıydı; o saat CLOCK_BOOTTIME'dır ve telefonda monotonik saatten 6,15 gün farklıydı, her gecikme yanlış çıkardı.)*
3. İki senaryo: video oynatılırken ve statik ekranda (`KEY_REPEAT_PREVIOUS_FRAME_AFTER`). *(Uygulama, 0.8 bulguları 70–71: video senaryosu iki türlü yapıldı, tekrarlanabilir hareketli içerik S1 + gerçek video S3; statik ekran, giriş yüzeyi son kareyi en çok ~10 kez tekrarlayıp sustuğu için "saniyede bir değişen ekran" S2 olarak ölçüldü, tam statik + tekrar kare S2R yalnız bilgi amaçlı.)*
4. İsteğe bağlı: HEVC ile aynı ölçüm (M4 donanımsal decode edebilir).
5. **Sonuç (2026-11-18, Galaxy S24 Ultra, Android 17, 1080×2340 @ 60 fps, donanım kodlayıcı):** H.264 medyan **22,2 ms (S1) / 22,0 ms (S2) / 20,7 ms (S3)**, p95 25–35, p99 26–43, düşen kare 0, ısınma yok; **kapı GEÇTİ**. HEVC aynı (21,7 ms). `KEY_LOW_LATENCY`/öncelik ölçülebilir etki yapmıyor (kodlayıcı `FEATURE_LowLatency` desteklemiyor). `max-fps-to-encoder` kayan noktalı verilmeli (yoksa 120 fps girer). Ayrıntı, tablo ve ham veri: `2026-11-14-quic-faz0-sonuclar.md` §0.8, bulgular 67–76, `docs/plans/data/2026-11-18-android-encoder-latency/`.

**Testler (beklenen sonuç).** En az 3 dk ölçüm; medyan ≤ 30 ms, p95 kaydedilir. Frame düşmesi/kararsız zaman damgası yok. *(Sonuç: tümü sağlandı; yapılan testler: 17 JVM birim testi, duman koşuları, her senaryo için 3 dk ölçüm.)*

**Bitti ölçütü.** Kapı "Encode ≤ 30 ms" için karar; geçmezse hedef 1080p 30 fps / 720p'ye iner. *(Karar: GEÇTİ, hedef 1080p/60 fps korunur; Faz 4 için uçtan uca bütçede kodlama payı medyanda ~22 ms, p99'da ~43 ms.)*

### [x] 0.9 Android: ses yakalama testi

**Amaç.** AudioPlaybackCapture'ın hangi popüler uygulamalarda çalıştığını ve telefon sesini kısmanın yakalanan sesi etkileyip etkilemediğini bilmek.

**Yapılacaklar.**
1. Test uygulaması: `AudioPlaybackCaptureConfiguration` (`USAGE_MEDIA`, `USAGE_GAME`, `USAGE_UNKNOWN`), 48 kHz stereo PCM16, `RECORD_AUDIO` izni, MediaProjection onayı.
2. Uygulamalar: Spotify, YouTube, YouTube Music, Chrome (tarayıcı sesi). Her biri için yakalanan sesin RMS'i (sessiz mi değil mi) kaydedilir. *(Uygulama, kullanıcı onaylı 2026-11-18: YouTube Music'te oturum olmadığı için denendi ama test edilemedi, yerine Samsung Müzik (yerel ton) kullanıldı; oynatma `dumpsys media_session`'dan doğrulandı, Spotify/Chrome için cihaza özgü oynat dokunuşu gerekti.)*
3. Telefon medya sesi %100 ve %20 iken yakalama seviyesi karşılaştırılır.
4. **Sonuç (2026-11-18, Galaxy S24 Ultra, Android 17):** YouTube, Chrome ve Samsung Müzik **yakalandı**; **Spotify yakalanamıyor** (oynatıcı `started` ama yakalama −120 dBFS, dijital sessizlik); YouTube Music test edilemedi. Yakalama **ses seviyesinden bağımsız** (sabit tonda %100 / %20 / %100: −9,1 / −9,1 / −9,1 dBFS). Yalnız `mediaProjection` türünde ön plan servisi yeterli (`microphone` türü gerekmedi). **Kapı GEÇTİ (4 test edilen uygulamadan 3'ü).** Ayrıntı: `2026-11-14-quic-faz0-sonuclar.md` §0.9, bulgular 77–83, `docs/plans/data/2026-11-18-android-audio-capture/`.

**Testler (beklenen sonuç).** Tablo: uygulama × (yakalandı/yakalanmadı) × (ses kısınca seviye değişti/değişmedi). Kapı: popüler uygulamaların en az 3'ü yakalanıyor. *(Sonuç: sağlandı, 3/4; yapılan testler: 15 JVM birim testi, analiz betiği kendi testi, duman koşuları, iki tam oturum.)*

**Bitti ölçütü.** Kapı "Popüler uygulamalar ses yakalamaya izin veriyor" için karar; Faz 4.7'nin (telefon tarafındaki ses) kararı için veri. *(Karar: GEÇTİ ama Spotify yakalanamıyor; Faz 4.7'de "oturum PLAYING ama yakalama dijital sessizlik" durumu tanınıp kullanıcıya gösterilmeli, ses seviyesi Mac'te ayrıca ayarlanmalı.)*

### [x] 0.10 Android: MediaStore'a doğrudan yazma (IS_PENDING + "rw")

**Amaç.** Bugün biten dosya Downloads'a **kopyalanıyor** (`FileInbox.kt:208`), bu da bitişte 2× disk demek. Kopyayı kaldıracak doğrudan MediaStore yazımının hızını ve resume'unu ölçmek. Sonuç Faz 2'deki Android disk kuralını belirler.

**Yapılacaklar.**
1. `MediaStore.Downloads` altında `RELATIVE_PATH = Download/Link to Mac`, `IS_PENDING=1` girdisi oluştur; `DATE_EXPIRES`'ı açıkça `şimdi + 6 saat` olarak ayarla (varsayılan ~7 gün; doğrulanır). *(Sonuç: varsayılan tam 7 gün doğrulandı; açık değer ne ekleme ne `update` ile korunuyor, `DATE_EXPIRES` ayarlanamıyor. Kullanıcı onaylı 2026-11-19: ölçüt "7 gün sabit + uygulama kendi bekleyen girdilerini temizler" olarak değişti.)*
2. `openFileDescriptor(uri, "rw")` ile 10 GB'ı 1 MiB bloklarla ardışık yaz; hızı `noBackupFilesDir`'e yazmayla karşılaştır.
3. Yazarken süreci öldür; yeniden başladıktan sonra bekleyen girdiyi bul (kendi bekleyen girdilerini sorgulama: `QUERY_ARG_MATCH_PENDING`), fd'yi aç, `FileChannel.position(offset)` ile kaldığı yerden devam et.
4. Sonuç dosyasının SHA-256'sı gönderilenle eşit olmalı; `IS_PENDING=0` sonrası galeride/Files'ta görünür.
5. Bekleyen girdinin süre sonunda silinip silinmediği (`DATE_EXPIRES` davranışı) gözlenir. *(Sonuç: MediaProvider bakım işi tetiklenebildi ve süresi dolmamış girdiler sağ çıktı; süresi dolmuş girdi üretilemediği için 7. gün silmesi gözlenemedi, doğrulanmadı.)*
6. **Sonuç (2026-11-19, Galaxy S24 Ultra, Android 17):** doğrudan `"rw"` yazma yerel yazmanın **%93'ü** (2095 / 2249 MB/s, 10 GiB ≈ 5 sn); bugünkü kopya yolu 10 GiB'ta bitişte **+25,3 sn ve +10,7 GB**; resume (3 GiB, 2 `kill -9`) bayt bayt doğru, SHA-256 eşit, artık bekleyen girdi yok; `IS_PENDING=0` sonrası dosya normal listede görünür; `DATE_EXPIRES` her zaman +7 gün, ayarlanamaz ve yenilenemez. **Kapı GEÇTİ; 6 saatlik saklama ölçütü kullanıcı onayıyla değiştirildi.** Ayrıntı: `2026-11-14-quic-faz0-sonuclar.md` §0.10, bulgular 84–90, `docs/plans/data/2026-11-19-android-mediastore/`.

**Testler (beklenen sonuç).** Yazma hızı yerel yazmanın ≥ %80'i (onaylı eşik); öldürme sonrası resume bayt-bayt doğru; hash eşit; süre sonu davranışı **bilinir** (kullanıcı onaylı 2026-11-19: eski ölçüt "6 saatlik saklamayla uyumlu" idi; `DATE_EXPIRES` ayarlanamadığı için yerine "7 gün sabit, uygulama kendi bekleyen girdilerini temizler" kondu). Olumluysa Faz 2'de Android bitiş kopyası ve 2× alan rezervasyonu kalkar (bu durumda 2.3/2.7 yeniden yazılır, kullanıcı onayıyla). Olumsuzsa ara kural `(size − have) + size` sürer. *(Sonuç: olumlu; 2.3 ve 2.7 kullanıcı onayıyla 2026-11-19'da yeniden yazıldı; yapılan testler: 19 JVM birim testi (üç mutasyon yakalandı), duman koşusu, 10 GiB × 5 koşu, 3 GiB resume.)*

**Bitti ölçütü.** "MediaStore'a doğrudan yazma" için karar ve sayılar sonuç dosyasında. *(Karar: GEÇTİ; 6 saatlik saklama ayarlanamıyor, yerine uygulamanın kendi bekleyen girdi temizliği kondu.)*

### [x] 0.11 Mac: boş CMIO Camera Extension (System Extension profili)

**Amaç.** Faz 5a'nın ön koşulunu erken doğrulamak: System Extension yeteneği olan provisioning profile alınabiliyor mu ve boş bir kamera uzantısı FaceTime'da görünüyor mu.

**Yapılacaklar.**
1. Apple Developer hesabında uygulama kimliği için System Extension yeteneği ve provisioning profile; `com.apple.developer.system-extension.install` entitlement'ı.
2. Spike projesinde boş bir CMIO Camera Extension hedefi (tek renkli frame üreten).
3. Developer ID ile imzala, notarize et, `/Applications` altına kopyala; `OSSystemExtensionRequest` ile etkinleştir; Sistem Ayarları'ndan onayla.
4. FaceTime'da kamera listesinde ve görüntüde gör.
5. **Sonuç (2026-11-19, macOS 27.2.1, SIP açık):** profil portalda elle alındı (explicit App ID `dev.grkn.LinkToMac.CameraSpike` + System Extension + Developer ID profili, yalnız ana uygulamaya gömülü; uzantı profilsiz, OBS düzeni); `notarytool` **Accepted**; `/Applications`'tan etkinleşti (Sistem Ayarları onayı, parolasız); "Link To Mac Kamera" `system_profiler` ve AVFoundation'da göründü; `--grab`: **188 frame / 6 sn (30,5 fps), %100 renk eşleşmesi, sapma 0,0**; FaceTime'da renkler doğru sırada; kaldırma çalıştı (kayıt yeniden başlatmaya kadar `terminated waiting to uninstall on reboot`). **Kapı GEÇTİ, Faz 5 donmuyor.** Ayrıntı: `2026-11-14-quic-faz0-sonuclar.md` §0.11, bulgular 91–99, `docs/plans/data/2026-11-19-mac-camera-extension/`.

**Testler (beklenen sonuç).** Uzantı kurulur, onay sonrası "Link To Mac Kamera" FaceTime'da seçilebilir ve renkli frame görünür; `notarytool` başarılı. *(Sonuç: sağlandı; yapılan testler: 17 birim testi (üç mutasyon yakalandı), profil denetimi (olumlu ve olumsuz), imza/yetki/hardened runtime doğrulaması, notarize + staple + `spctl`, `systemextensionsctl` durumları, `system_profiler`, `--grab` piksel ölçümü, FaceTime'da görsel doğrulama, kaldırma.)*

**Bitti ölçütü.** Kapı "Camera Extension çalışıyor" için karar; geçmezse Faz 5 donar (diğer fazlar etkilenmez). *(Karar: GEÇTİ. Faz 5.3/5.4 için kurallar sonuç dosyasında, bulgu 98: gerçek `dev.grkn.LinkToMac` için ayrı App ID + profil gerekir, `build-release.sh` profili gömmeli, uzantı profilsiz ve uygulamadan önce imzalanmalı.)*

### [x] 0.12 Karar kapılarını değerlendir ve planı güncelle

**Amaç.** Faz 0 sonuçlarını kapılara bağlamak, yedek yollara geçilecekse ilgili aşamaları bu dosyada yeniden yazmak.

**Yapılacaklar.**
1. Her kapı için geçti/kaldı, sayı ve gerekçe: Interop + kalıcı kimlik · Mac'te DATAGRAM · stream/sn (60 yalnız video; ~110 video + ses) · 10 GB hız · encode ≤ 30 ms · popüler uygulama ses yakalama · Camera Extension · MediaStore doğrudan yazma.
2. Sayısal eşikler (0.5, 0.7, 0.8, 0.10 ve plandaki diğerleri) 2026-11-14'te kullanıcı tarafından onaylandı; ölçümler sapmayı gerektiriyorsa yalnız kullanıcı onayıyla güncellenir ve ilgili aşama yeniden yazılır.
3. Kapıya göre plan düzenlemesi **kullanıcı onayıyla**: kaldıysa yedek aşamalar eklenir/koşullu aşamalar silinir (Faz 3.4 "yedek akış", Faz 4.4 ses taşıma yolları, Faz 2 kapsamı, Faz 5 durumu); özet tablosundaki hedefler (gecikme) güncellenir.
4. Sonuç dosyası ve bu dosya birlikte commit edilir.
5. **Sonuç (2026-11-19, kullanıcı onaylı):** kapı tablosu doldu (9 satır): Interop + kimlik, DATAGRAM, 10 GB hız, encode, MediaStore, Camera Extension **geçti**; ses yakalama **3/4 geçti** (Spotify yok); stream/sn **s-60 geçti, s-110 kaldı**; Mac QoS **kabul, kriter 5 kanıtsız**. Plan düzenlemeleri uygulandı: 3.4'teki tek akışlı yedek silindi; 4.5 silindi (mezar taşı), 4.6 koşulu yeniden hedeflendi, ses yolu DATAGRAM; 3.3/3.4/3.6/4.1/4.4/4.9/4.11/5.3/5.4/2.6 Faz 0 bulgularına göre güncellendi; risk tablosu ve plan kararı (10) işlendi. Ayrıntı: `2026-11-14-quic-faz0-sonuclar.md` "Karar kapıları".

**Testler (beklenen sonuç).** Sonuç dosyasında her kapının satırı dolu; bu dosyada artık geçerli olmayan koşullu aşama kalmamış; kullanıcı onayı kayıtlı.

**Bitti ölçütü.** Faz 1'e başlanabilir: Mac QUIC yolu (Network.framework mı quinn mi) ve ses/video taşıma kararları kesin. *(Karar: Mac yolu Network.framework (quinn + uniffi gerekmedi); ses DATAGRAM ile; video kare başına uni stream ile. Faz 1'e başlanabilir.)*

### [x] 0.13 Faz 0 genel testi

**Yapılacaklar ve beklenen sonuç.**
- Sonuç dosyasındaki 0.1–0.11 sonuçları eksiksiz ve tarihli; spike dalı `spike/quic-faz0` etiketlenip arşivlendi, ana dala yalnız kalıcı parçalar girecek: 0.1'in çıktısı (crate iskeleti, `build-so.sh`, `QuicCore.kt`, Gradle uyarısı, `.gitignore` satırları), DER yazıcı ve olası DATAGRAM sarmalayıcı; `quicPing` ve Settings'teki geçici satır atılır.
- Regresyon: ana dalda Mac testleri, Android JVM testleri, `bun run lint && npx tsc --noEmit && bun run test` geçer (Faz 0 ana dalı bozmamış).
- Kapı kararları kullanıcı tarafından onaylı.
- **Sonuç (2026-11-19, kullanıcı onaylı kapsam):** spike kodu tek commit olarak arşivlendi (`04b309b`, etiket `archive/quic-faz0`); kalıcı dal `feat/quic-foundation` (`d9812fc` belgeler, `dab3d39` Rust crate + Android build zinciri, `2adbe73` Mac kimliği + hız denetleyicisi) `main`'e birleştirilmedi ve push edilmedi (yerel dal kararı); `files.tsx` düzeltmesi ayrı dalda (`fix/files-too-many-renders`, `955ef9e`, cihazda doğrulanmadı). Regresyon temiz dalda: Mac **174**, Rust **20** + clippy temiz, `:selfadb:testDebugUnitTest` **79 test / 0 hata**, lint + log-gizliliği + `tsc` + bun **59** yeşil. `quicPing`, Settings satırı, `interop_client` ve `spikes/` kalıcı dala girmedi. Ayrıntı: `2026-11-14-quic-faz0-sonuclar.md` "Faz 0 kapanışı".

---

## [x] Faz 1 — QUIC iskeleti ve iki yönlü `cmd`

Faz 1 sonunda iki uygulama birbirine `cmd` gönderebilir ve bu kanal üzerinden QUIC oturumu açıp kapatabilir; **henüz hiçbir
özellik QUIC kullanmaz.** Büyüklük: **M**. Kontrol düzlemine (`clip`, `note`, `sms`, `file`, `stat`, BLE, LAN HMAC el
sıkışması) dokunulmaz; sunucu (`server/`) değişmez.

### [x] 1.1 Mac `cmd` göndericisi

**Amaç.** Bugün `cmd` yalnız telefon → Mac yönünde çalışıyor (Mac yalnız çözüyor: `RelayClient.swift:1294`, `LanServer.swift:263`).
Mac → telefon yönünü eklemek.

**Yapılacaklar.**
1. Foundation-only saf yardımcı `CommandFrame` (örn. `mac/Sources/LinkToMac/RelayProtocol.swift` içinde ya da `Quic/QuicControl.swift`):
   `static func make(action: String, keyBase64: String) -> [String: Any]?` → `ClipCodec.encode(action, key, type: "cmd")` ile mühürler,
   `{"t":"cmd","nonce":…,"ct":…}` döner. Test hedefinin derleyebilmesi için dosya `project.yml`'de `LinkToMacTests` kaynaklarına eklenir.
2. `RelayClient.swift`: `func sendCommand(_ action: String) -> Bool` — relay joined ise WS'ye yazar.
3. `LanServer.swift`: `func sendCommand(_ action: String)` — auth'lu tek peer'e aynı frame şekliyle yazar. *(1.1'de düzeltildi, kullanıcı onaylı 2026-11-19: `Void` döner, kardeş göndericiler gibi kendi kuyruğunda şifreler; "peer erişilebilir mi" bilgisi `lanPeerConnected` bayrağından gelir, seri kuyruktan eşzamanlı `Bool` `queue.sync` gerektirirdi.)*
4. Yönlendirme *(saf fonksiyon `CommandRoute.choose(lanConnected:relayOnline:)`, `RelayProtocol.swift`'te, testli)*: tek link üzerinden gider (`lanPeerConnected` ise LAN, değilse relay; dosyadaki "tek taşıma" mantığıyla aynı). İki linke birden
   gönderilmez (çift teslimi önlemek için). Link yoksa `false` döner; kuyruğa alınmaz (`q.req` taze olmalı).
5. Saat farkı: ClipCodec ±120 sn tazelik penceresi geçerli; saat farkı büyükse cmd reddedilir (mevcut davranış, değişmez).

**Dosyalar.** `RelayProtocol.swift` (`CommandFrame`, `CommandRoute`, `ClientMessage.cmd`), `RelayClient.swift` (`onLocalCommand`, `sendCommand`), `LanServer.swift`, `LinkToMacApp.swift` (kanca), `mac/project.yml` (`ClipCodec.swift` test hedefine), `mac/Tests/CommandFrameTests.swift`.

**Testler (beklenen sonuç).** swift-testing: sabit anahtarla üretilen frame'i telefonun kullandığı `ClipCodec.decode(type:"cmd")` karşılığı çözer ve eylem eşittir;
yanlış anahtar → nil; `type:"clip"` ile çözme → nil (tip bağlama); eski zaman damgası → nil. `xcodebuild … test` geçer, uygulama derlenir.

**Bitti ölçütü.** Mac her iki linke `cmd` yazabiliyor; saf yardımcı testli. *(Sonuç, 2026-11-19: **geçti.** `CommandFrameTests` 15 test (taze çerçeve ve yeniden oynatma, yanlış anahtar, tip bağlama, eski ve ileri zaman damgası + olumlu kontrol, geçersiz anahtar/boş eylem, `ClientMessage.cmd` JSON biçimi, `CommandRoute` dört durum); üç mutasyon ayrı testler tarafından yakalandı (AAD tipi 4 test, rota önceliği 1, boş eylem koruması 1); tüm Mac testleri **189** geçti (174 + 15), uygulama hedefi uyarısız derleniyor. Mac → telefon teslimi cihazda **doğrulanmadı**: telefon henüz `cmd` çözmüyor, uçtan uca doğrulama 1.2'nin testi.)*

### [x] 1.2 Android `cmd` alıcısı

**Amaç.** `RelayClient.kt` ve `LanClient.kt` bugün gelen `cmd`'yi dağıtmıyor (yalnız `stat`, `sms`, `file` vb.). Alıcı eklemek.

**Yapılacaklar.**
1. `RelayClient.kt` ve `LanClient.kt`: gelen `"t":"cmd"` frame'i `ClipCodec.decode(nonce, ct, key, "cmd")` ile çözülür → `onCmdReceived(action: String)`.
2. `ConnectionManager.kt`: iki istemciyi tek `onCmd` çıkışında birleştirir (mevcut `onSmsReceived` kalıbı).
3. `ClipForegroundService.kt`: `handleInboundCmd(action)` — `{` ile başlıyorsa JSON dağıtıcıya (1.3) gider; diğer düz string'ler bilinmeyen eylem olarak loglanıp yok sayılır.
4. Log kuralı: yalnız uzunluk ve durum loglanır; eylem metni, sid, port, fp, tok asla (`check-log-privacy.mjs`).

**Dosyalar.** `InboundCmd.kt` (yeni, saf Kotlin: `open`/`classify`/`route`), `RelayClient.kt`, `LanClient.kt`, `ConnectionManager.kt`, `ClipForegroundService.kt`, `src/test/.../CmdReceiveTest.kt`, `src/test/java/android/util/Base64.kt` (yalnız test kılıfı, Kotlin çünkü repo `*.java`'yı bilerek yok sayıyor: `ClipCodec` Android'in `Base64`'ünü kullanıyor, JVM'de stub `null` döner).

**Testler (beklenen sonuç).** JVM: ClipCodec ile mühürlenmiş JSON string'in alıcıdan doğru çıktığı; bozuk/yanlış anahtarlı/eski zaman damgalı frame'in istisnasız yok sayıldığı; bilinmeyen düz string'in dağıtıcıya gitmediği.
`./gradlew :selfadb:testDebugUnitTest` ve `bun run lint` (log gizliliği) geçer.

**Bitti ölçütü.** Telefon Mac'ten gelen `cmd`'yi alıp tek noktada dağıtıyor; relay ve LAN'da aynı yol. *(Sonuç, 2026-11-19: **geçti.** `CmdReceiveTest` 15 test (14 koşar + 1 elle çapraz-dil kanıtı): taze çerçeve, yanlış anahtar/biçimsiz anahtar, tip bağlama, yeniden oynatma, eski ve ileri zaman damgası + olumlu kontrol, bozuk girdi istisnasız `null`, `classify`, `route`; üç mutasyon ayrı testlerce yakalandı (AAD türü 6 test, JSON tanıma 2, bilinmeyeni dağıtıcıya gönderme 1); tam `selfadb` JVM paketi **94 test / 11 süit, 0 hata** (79 + 15, 1 atlanan = elle kanıt); `bun run lint` log gizliliği 105 dosya temiz, `tsc` 0 hata. **Çapraz dil kanıtı geçti:** Mac'in gerçek `ClipCodec.swift` + `CommandFrame`'iyle mühürlenen taze çerçeve (Türkçe karakter ve emoji dahil JSON eylem) Kotlin `ClipCodec`'inde aynen çözüldü; yanlış beklenen eylem ve yanlış anahtarla olumsuz kontroller başarısız oldu. **Cihazda doğrulanmadı:** Mac'te `sendCommand`'ın tetikleyicisi henüz yok, uçtan uca cihaz testi 1.11'de ve Mac tetikleyicisi geldiğinde (1.6/1.8). JSON eylem şimdilik yalnız loglanıyor (`dispatchCmdJson` yer tutucusu), gerçek dağıtıcı 1.3'te.)*

### [x] 1.3 JSON eylemler: `q.req`, `q.accept`, `q.offer`, `q.reject`, `q.end`

**Amaç.** `cmd` eylemi bugün düz string (`"lock"`). Yeni eylemler JSON string olarak gider; eski Mac bunları yok sayar, kırılmaz.

**Yapılacaklar.**
1. Biçimler (hepsi JSON object, string olarak mühürlenir):
   - `{"a":"q.req","sid":"<uuid>","kind":"cast|file|audio|cam", …kind'a özgü alanlar}`
   - `{"a":"q.accept","sid":…}` (isteği alan taraf kabulünü bildirir; telefon, kullanıcı onayından sonra)
   - `{"a":"q.offer","sid":…,"port":<int 1024–65535>,"fp":"<64 küçük hex>","tok":"<base64url, 32 bayt>"}`
   - `{"a":"q.reject","sid":…,"reason":"relay|busy|denied|unsupported|timeout"}`
   - `{"a":"q.end","sid":…}`
2. **Kabul akışı (onaylandı, 2026-11-14):** `q.accept` ile isteği alan taraf kabulünü bildirir. İstek Mac'ten gelirse (cast, cam; kullanıcı onayı gerektirenler) `q.req` → telefon kullanıcı onayı → `q.accept` → `q.offer`. İstek telefondan gelirse (file) kabul adımı yoktur: `q.req` → Mac doğrudan `q.offer` (ya da `q.reject busy|denied`). Mac isteyen taraf iken `q.accept` olmadan `q.offer` gönderilmez; `q.accept` gelmezse oturum `timeout` ile düşer.
3. Mac `handleCommand(_:)` (`RelayClient.swift:1335`): `"lock"` aynen; `{` ile başlıyorsa JSON ayrıştırılıp QUIC denetleyicisine (1.6) verilir; ayrıştırılamayan/bilinmeyen `a` değeri `ignoring unknown action` olarak loglanıp yok sayılır.
4. Android dağıtıcı (1.2) aynı şemayı ayrıştırır.
5. Sınırlar: eylem string'i ≤ 4 KiB; `sid` yalnız UUID; `kind` yalnız dört değer (debug derlemede ek `echo`); bilinmeyen alanlar yok sayılır (ileri uyum).
6. Eski sürüm uyumu: eski Mac JSON eylemi "bilinmeyen eylem" olarak yok sayar, kilitlemez, çökmez.

**Dosyalar.** `mac/Sources/LinkToMac/Quic/QuicControl.swift` (modeller, `parse`, `encode`, `QuicHandshake`), `RelayClient.swift` (`handleCommand` dalı, `onQuicControl` kancası), `mac/project.yml`, `.../quic/QuicControl.kt` (Kotlin aynası), `ClipForegroundService.kt` (`dispatchCmdJson` gerçek ayrıştırma, `onQuicAction` kancası), testler: `QuicControlTests`/`QuicHandshakeTests` (Swift), `QuicControlTest`/`QuicHandshakeTest` (Kotlin).

**Testler (beklenen sonuç).** Swift ve Kotlin aynı girdilerle: her eylem doğru ayrışır; geçersiz `sid`/`kind`/`port`/`fp`/`tok` reddedilir; 4 KiB üstü reddedilir; `"lock"` hâlâ kilit eylemi olarak sınıflanır; bilinmeyen JSON eylemi yok sayılır; bozuk JSON istisna fırlatmaz.
Eski Mac sürümüyle elle deneme: yeni eylem gönderildiğinde log satırı çıkar, davranış değişmez.

**Bitti ölçütü.** Her iki uç da yeni eylemleri ayrıştırıyor; `q.accept` akışı (iki istek yönü) ve zaman aşımı testli. *(Sonuç, 2026-11-19: **geçti.** İki dilde aynı vaka tabloları: Swift 51, Kotlin 52 yeni test (Kotlin'de 1'i manuel kanıt, atlanır); tüm Mac testleri **240**, `selfadb` JVM **146** (2 atlanan manuel kanıt) geçti, log gizliliği 106 dosya temiz, `tsc` 0 hata. Her dilde 5 mutasyon (port alt sınırı, `tok` kanonik denetimi, `echo` kapısı, kabulden önce offer, `sid` küçük harf) ayrı testlerce yakalandı. Eşlik: altın dizge blokları iki test dosyasında bayt-bayt aynı; **Mac'in gerçek `encode` çıktısı Kotlin'de ayrıştı ve birebir yeniden üretildi**, kurcalanmış satırla olumsuz kontrol başarısız oldu. Netleştirmeler: `tok` dolgusuz 43 karakter kanonik base64url, `sid` küçük harfe normalize, `port` JSON tamsayı (53125.0 ve 5.3125e4 geçersiz), sondaki virgül protokolde tanımsız (Foundation ve org.json ikisi de hoş görüyor). **Yapılamayan:** plandaki "eski Mac sürümüyle elle deneme": telefonda JSON `cmd` gönderen bir yer yok, yerine kod okuması (eski Mac `default` dalı "bilinmeyen eylem" olarak yok sayar) ve yeni testler; elle deneme Faz 1 genel testine (1.11) kalır. Oturum/teklif bekleme süreleri 1.6/1.8'e bırakıldı; yalnız 60 sn kabul bekleme `QuicHandshake`'te.)*

### [x] 1.4 `stat.caps` (iki yönde)

**Amaç.** Karşı tarafın QUIC desteğini öğrenmek; desteklemiyorsa özellikleri UI'da gizlemek.

**Yapılacaklar.**
1. `stat`'a opsiyonel `caps: ["q1"]` alanı eklenir. Alanlar zaten eklemeli; alıcı yalnız mevcut alanları günceller (batarya/yakınlık frame'lerini ezmez).
2. Mac: `currentStatPayload()` `caps`'i birleştirir; `RelayClient`'ta `peerCaps` saklanır. Telefon: stat üreticisi `caps`'i ekler; `macCaps` saklanır.
3. Peer çevrimdışı olunca `caps` sıfırlanır; sonraki `stat` ile yeniden kurulur. Henüz `stat` gelmediyse "desteklenmiyor" sayılır.
4. `quicAvailable` türetilmiş değeri (LAN-direct link + karşı taraf `q1`) 2. fazdan itibaren UI'ın kullanacağı tek kapı olur.

**Dosyalar.** `RelayClient.swift`, `.../ClipForegroundService.kt`, `.../quic/QuicControl.{swift,kt}`, `protocol-vectors/quic-control.json` (stat bölümü).

**Testler (beklenen sonuç).** Vektör: `caps` içeren stat ayrışır; `caps` içermeyen stat mevcut `caps`'i değiştirmez; peer çevrimdışı olayı `caps`'i sıfırlar; bilinmeyen kapasite adları yok sayılır. Swift ve Kotlin aynı vektörleri geçer.

**Bitti ölçütü.** İki uç birbirinin QUIC desteğini `stat` ile öğreniyor; eski peer'de özellikler kapalı. *(Sonuç, 2026-11-19: **geçti.** `QuicCaps`/`PeerCaps` iki dilde; ortak vektörler `protocol-vectors/quic-control.json` (yalnız `stat` bölümü, 22 vaka: `parse`, `sequence`, `available`, `advertise`), Swift 9 ve Kotlin 8 yeni test; tüm Mac testleri **249**, `selfadb` JVM **154** (3 atlanan manuel kanıt) geçti, log gizliliği 106 dosya temiz, `tsc` 0 hata. Her dilde 5 mutasyon: Swift'te 5/5, Kotlin'de 4/5 yakalandı (5.'si eşdeğer mutant: dizge olmayan bir JSON öğesi `q1`'e dönüşemez). Çapraz kanıt: Mac'in kendi kodunun yazdığı `stat` (`"caps":["q1"]` dahil) Kotlin'de `q1` olarak okundu, `caps`'siz `stat` ile olumsuz kontrol başarısız oldu. **Kullanıcı kararı (zamanlama):** `q1` her tarafta kendi parçası var olunca ilan edilir; `RelayClient.supportsQuic` (1.6) ve `PHONE_SUPPORTS_QUIC` (1.7) şimdilik `false`, bu yüzden canlı `stat` çerçevesi değişmedi (korumalar birim testli, `statFragment(false) == nil` ve `advertised(false)` boş). Netleştirmeler: bozuk (dizi olmayan) `caps` mevcut durumu bozmaz; Mac'te eş, relay VE LAN'dan birden çıkınca çevrimdışı sayılır (`lanPeerChanged`). **Vektör dosyası** plan 1.5'in dosyası: 1.4 onu yalnız `stat` bölümüyle kurdu, 1.5 kapsamını görmedim. **Cihazda doğrulanmadı** (anahtarlar kapalı, canlı `stat` değişmiyor); uçtan uca caps değişimi 1.6/1.7'de anahtarlar açılınca ve 1.11'de.)*

### [x] 1.5 Vektörler: `protocol-vectors/quic-control.json`

**Amaç.** Elle yansıtılan yeni biçimlerin (Swift ↔ Kotlin) kaymasını testle engellemek (mevcut `file-frame.json` yaklaşımı).

**Yapılacaklar.**
1. `quic-control.json`: (a) eylem örnekleri ve geçerli/geçersiz kabul kuralları (1.3), (b) `q.offer` alan doğrulamaları (`fp` 64 küçük hex, `tok` 43 karakter base64url, `port` aralığı), (c) uni stream tip başlığı (varint `0x01/0x02/0x03`), (d) `caps` stat örnekleri (1.4), (e) ALPN değeri (0.3 kararı).
2. `protocol-vectors/README.md` yeni dosyayı anlatır.
3. Swift `QuicControlVectorTests` (`FileFrameVectorTests` kalıbı) ve Kotlin `QuicControlVectorTest` aynı dosyayı `../protocol-vectors/` yolundan okur.

**Dosyalar.** `protocol-vectors/quic-control.json`, `protocol-vectors/README.md`, `mac/Tests/QuicControlVectorTests.swift`, `.../src/test/.../QuicControlVectorTest.kt`.

**Testler (beklenen sonuç).** İki test paketi aynı dosyada geçer. Sağlık denemesi: bir vektör bilerek bozulunca iki paket de kırmızıya döner; geri alınınca yeşil.

**Bitti ölçütü.** Yeni biçimler vektörle sabit, iki platform aynı dosyayı koşuyor. *(Sonuç, 2026-11-19: **geçti.** `quic-control.json` artık `constants`, `actions` (110 vaka: ayrıştırma + altın dizgeli üretim), `channels` (19), `stat` (22, 1.4) ve `handshake` (29 senaryo) bölümlerini taşır; Swift `QuicControlVectorTests` ve Kotlin `QuicControlVectorTest` aynı dosyayı koşar, Rust `tests/vectors.rs` ALPN'i sınar. Plan metninden **onaylı sapmalar:** (1) el sıkışma senaryoları eklendi (kullanıcı kararı); (2) 1.3'ün satır içi vaka tabloları ve elle kanıt testi silindi, vektöre taşındı (Mac 249→205, selfadb JVM 154→109 test; vaka sayısı tablodan vektöre geçti, kaybolan vaka yok); (3) yeni saf kod: `QuicChannel` (varint, iki dilde), `QuicControl.alpn`/`ALPN`, `defaultAcceptTimeoutMs`; (4) Rust ALPN testi, `serde_json` yalnız dev-bağımlılık (üretim ağacında yok). Doğrulama: bağımsız Python referansı vektörlerle 0 uyumsuzluk; sağlık denemesi (4 vektör bozuldu → Swift 4, Kotlin 3, Rust 1 kırmızı; geri alınca yeşil); mutasyon yeniden koşusu Swift 16/17, Kotlin 15/17 — kalan 3'ü gerekçeli: S16/K16 eşdeğer (`AwaitingUser` evresine yalnız soran olmayan telefon girer, `!iRequested` fazlalık), K17 `org.json`'ın JVM'de ondalığı `BigDecimal` vermesinden (Android'de `Double`; ikisi de `else → null`), daha geniş `is Number` mutasyonu yakalandı. **Bulgu:** Gradle test görevi vektör klasörünü girdi saymıyordu, vektör değişince testler sessizce atlanıyordu (`build.gradle`'a `inputs.dir` eklendi). Handshake'in kendi `sid.lowercased()` savunması artık yalnız `parse` üzerinden dolaylı sınanıyor (eşdeğer mutant).)*

### [x] 1.6 Mac `QuicListener` (kimlik, offer, token, zaman aşımları)

**Amaç.** Mac sunucu tarafı: istek gelince UDP dinleyiciyi açmak, `q.offer` göndermek, token'ı doğrulamak, oturumu sonlandırmak.
Bu aşama **0.3 bulgularına** (`docs/plans/2026-11-14-quic-faz0-sonuclar.md`, kullanıcı onaylı 2026-11-14) göre yazıldı: Network.framework'te Mac tarafı bağlantıyı karşı tarafa kapattıramaz, reddetme ve sonlandırma protokol içinde taşınır.

**Yapılacaklar.**
1. 0.2'deki `QuicIdentity` ve DER yazıcı kalıcı koda taşınır (yoksa ilk kullanımda bir kez üretilir); Unpair'de kimlik silinip yeniden üretilir.
2. `Quic/QuicListener.swift`: `NWListener` (UDP, varsayılan 53125; doluysa boş bir port seçilir ve offer'da bildirilir), QUIC seçenekleri (ALPN, TLS 1.3, kalıcı kimlik). Parametreler `NWParameters(quic: options)` ile kurulur. **Dinleyiciye yalnız `newConnectionGroupHandler` atanır** (`newConnectionHandler` de atanırsa dinleyici `EINVAL` ile başlamaz); stream'ler `group.newConnectionHandler` ile alınır ve stream kimliği (`streamIdentifier`) stream `.ready` olunca okunur.
3. Oturum durum makinesi (`Quic/QuicSession.swift`, saf Swift, test edilebilir): `idle → requested → accepted → offered → connected → ended` (telefon isteyen taraf ise `accepted` atlanır); aynı anda tek oturum; ikinci `q.req` → `q.reject busy`.
4. `tok`: `SecRandomCopyBytes` ile 32 bayt, oturum başına; ilk stream'in ilk baytları `tok`; sabit zamanlı karşılaştırma. 5 sn içinde gelmezse ya da eşleşmezse **protokol içinde reddedilir**: oturum stream'inde `NO\n` + FIN yazılır ve karşı taraf bağlantıyı kendisi kapatır. **Bulgu (0.3):** `group.cancel()`, uygulama hata kodu ayarlansa ve oturum stream'i önce iptal edilse bile, karşı tarafa bağlantıyı kapattırmıyor (45 sn sonra bile açık göründü). Reddedilen bağlantı 5 sn içinde kapanmazsa Mac kendi kaynaklarını yine de grubu iptal ederek serbest bırakır.
5. Süreler: oturumu Mac sonlandırırken **önce karşı tarafa söyler** (`q.end` `cmd` + oturum stream'inde `END\n`) ve karşı taraf bağlantıyı kapatır; Mac yerel kaynaklarını (grup, dinleyici) kendi tarafında serbest bırakır ama bunun karşı tarafa kapanış sinyali vermediği (0.3 bulgu 5) hesaba katılır. `q.end` alan ya da 30 sn boşta kalan oturumda dinleyici kapanır (port serbest kalır).
6. Debug derlemede `kind:"echo"`: oturum stream'inde ve DATAGRAM'da gelen baytları geri yazar (0.4 geçti). Release'te yoktur. **Mac DATAGRAM yöntemi (0.4, bulgu 9):** dinleyicide `maxDatagramFrameSize = 1200` (Mac `usableDatagramFrameSize` 1440, quinn `max_datagram_size` 1191); grup `ready` olunca `NWProtocolQUIC.Options` (`isDatagram = true`) ile `group.extract(connectionTo: nil, using:)` çağrılıp datagram akışı alınır, `receiveMessage` döngüsüyle okunur. **Grup düzeyindeki `group.send(content:to:message:)` ve `setReceiveHandler` ile deneme hata vermeden sessizce kaybolur; kullanılmaz.**
7. `NSLocalNetworkUsageDescription` (`Info.plist:55`) yeterli; UDP dinleyici yeni Bonjour girişi istemez. Hardened runtime altındaki davranış Faz 6.8'de ayrıca denenir.
8. **Stream kredisi alıcıda yönetilir (0.5 bulgusu, kullanıcı onaylı 2026-11-15).** Network.framework yeni stream kredisini (MAX_STREAMS) **kendiliğinden vermez**: `initialMaxStreamsUnidirectional = 100` iken gönderici tam 100 uni stream sonra `open_uni()`'de sonsuza dek bekler (stream'ler okunup serbest bırakılmış olsa bile); 2⁶⁰ verilse bile bağlantı tam 4096 stream'de tıkanır (değer kırpılıyor). Çözüm: dinleyici makul bir başlangıç verir (`initialMaxStreamsUnidirectional = 1000`) ve her 10 tamamlanan stream'de grubun `NWProtocolQUIC.Metadata.localMaxStreamsUnidirectional` değerini `tamamlanan + 1000` yapar (`group.metadata(definition: NWProtocolQUIC.definition)`). Hesap saf bir fonksiyondur (`StreamCredit.limit(completed:headroom:)`) ve testlidir. Aynı kural bidi stream'ler için `localMaxStreamsBidirectional` ile yapılır.

**Dosyalar.** `mac/Sources/LinkToMac/Quic/{QuicListener,QuicSession,QuicIdentity,DERWriter}.swift`, `mac/Tests/QuicSessionTests.swift`.

**Testler (beklenen sonuç).**
- swift-testing (saf durum makinesi, enjekte edilen saatle): geçişler; ikinci istek `busy`; 30 sn boşta kapanma; geçersiz token'da kapanma; `q.offer` alanları vektörle uyumlu; token karşılaştırması sabit zamanlı yardımcıyla.
- Telefon olmadan entegrasyon: `quic-core/examples/echo_client.rs` (0.3'teki atılabilir `interop_client.rs`'ten türetilir) Mac üzerinde localhost'a bağlanır — doğru `fp`+`tok` ile echo çalışır; yanlış `tok` ile ilk stream'den ≤ 1 s içinde oturum stream'inde `NO` döner ve istemci bağlantıyı kapatır; yanlış `fp` ile el sıkışma reddedilir; 30 sn sonra `lsof -iUDP:53125` boş.
- Stream kredisi: `StreamCredit` saf birim testi (tamamlanan + pay, sınır değerleri); entegrasyon: istemci localhost'a 5000'den fazla (4096 sınırını aşan) kısa uni stream açar, hiçbiri tıkanmaz ve hepsi alınır (kredi yükseltmesi kapatılınca 4096'da tıkandığı da bir kez doğrulanır).

**Bitti ölçütü.** Mac, istek üzerine dinleyici açıp offer verebiliyor; token/süre kuralları ve stream kredisi yönetimi testli. *(Sonuç, 2026-11-20: **geçti.** Saf çekirdek `QuicSession` (enjekte saat/token, etki listesi; 44 test, mutasyon 16/17, kalan Q04 eşdeğer: `authenticated == nil` zaten `state == .offered` ile örtülü), Network.framework yapıştırıcısı `QuicListener` + sürücü `QuicServer` + bağlayıcı `QuicService`, Rust `echo_client` örneği (10 senaryo, 2 birim testi) ve `QuicListenerIntegrationTests` (14 test, localhost, gerçek NWListener ↔ quinn): doğru fp+tok → OK + oturum ve datagram echo; yanlış tok → ≤ 1 s içinde `NO`, istemci kendi kapatır, offer geçerli kalır; yanlış fp → el sıkışma reddi, dinleyici sürüyor; 5000 uni stream hiç tıkanmaz (`COUNT` hepsini bildirir); kredi yükseltmesi kapalıyken başlangıç sınırı 1000'de tıkanır, 2⁴⁰ başlangıç sınırı 4096'da kırpılır (0.5 bulgu 14 yeniden doğrulandı); 53125 doluyken offer başka port bildirir; ikinci istek `busy`, aynı token'la ikinci bağlantı `OK` almaz; `q.end`/boşta 30 sn/kullanılmayan offer sonrası UDP portu serbest. Mac 205→263 test (+44 saf, +14 entegrasyon), Rust 22 + 2 örnek testi, selfadb JVM 109, bun 59, log-gizliliği 106 dosya temiz. Dinleyici mutasyonları 9/10 + 2/2 (release mantığı). **İki yeni Network.framework bulgusu:** (19) datagram, veri akışı yokken `group.newConnectionHandler`'a stream kimliği 0 olan bir *bağlantı* olarak düşer (oturum akışıyla aynı kimlik), yalnız `usableDatagramFrameSize > 0` onu ele verir; ilk akış sanılınca gerçek oturum akışı reddediliyor ve `NO` datagram olarak geri gidiyordu (rol artık `.ready`'de verilir); (20) `group.cancel()` tek başına, karşı taraf bağlı kaldıkça bağlantının kendi UDP soketini bırakmaz; önce tüm stream bağlantıları ve datagram akışı iptal edilir (`release`). **Plan metninden sapmalar (onaylı planda belirtildi):** yeni dosya `QuicService.swift`; etki listesi deseni; desteklenen kind yalnız DEBUG `echo`, diğerleri `unsupported`; `supportsQuic = true`; oturum akışı tel biçimi = ilk bidi stream, ilk 32 ham bayt token; entegrasyon Swift testinden Rust ikilisi çağırarak (ikili yoksa atlanır, `mac/scripts/quic-it.sh`); debug echo `COUNT` protokolü. **Sapma/ek:** plan 'kredi kapatılınca 4096'da tıkanır' diyordu; gerçekte başlangıç 1000 ise 1000'de durur, 4096 yalnız devasa başlangıç sınırında görülür, ikisi de ayrı testle sabitlendi. Release'te debug echo yokluğu `quic-it.sh --release` ile (Debug'da var olduğu pozitif kontrolle) doğrulandı. **Bilinen boşluk:** bilinmeyen kanal varint'li stream'in iptali ve tamamlanan stream'in `cancel()`'i (bellek) entegrasyonda doğrudan sınanmıyor; hat/idle/bağlantı kaybı yaşam döngüsü 1.8'de.)*

### [x] 1.7 Android quinn çekirdeği + JNI

**Amaç.** Android istemci tarafı: `fp` doğrulamalı bağlantı, stream ve DATAGRAM işlemleri, istatistik, Kotlin arayüzü.

**Yapılacaklar.**
1. Rust API (`quic-core/src/`): `connect(host, port, fp_hex, tok_b64) -> handle`; özel `ServerCertVerifier` yalnız `SHA-256(end-entity DER) == fp` kabul eder (sabit zamanlı karşılaştırma), diğer her şeyi reddeder; yalnız TLS 1.3; ALPN (0.3'te sabitlenen).
2. Transport: keep-alive 5 sn (oturum boyunca), idle timeout 30 sn, DATAGRAM açık, congestion controller varsayılan (0.6 sonucuna göre BBR denenir).
3. İşlemler: oturum bidi stream'i açma (ilk baytlar `tok`), `open_uni(type)`, `accept_uni()`, `send_datagram`, `recv_datagram`, `close(code)`, her 500 ms `stats()` (RTT, cwnd, kayıp).
4. JNI: `quic/QuicCore.kt` (handle `Long`), olaylar Rust iş parçacığından tek bir Kotlin executor'üne aktarılır; RN köprüsünden medya baytı geçmez.
5. `quic/QuicManager.kt`: `q.offer` alınca LAN-direct bağlantının eş adresine (yalnız bellekte, loglanmaz, saklanmaz; `LanClient` bu adresi açığa çıkarır) bağlanır.
6. Hata kodları: `FpMismatch`, `TokenRejected` (oturum stream'inde `NO` alınınca; bağlantıyı Mac kapatmaz, telefon kendisi kapatır, 1.6), `Timeout`, `LinkLost` (Kotlin enum), loglarda yalnız kod adı.
7. **Dosya akışı okuması toplu yapılır (0.6 bulgusu, kullanıcı onaylı 2026-11-15).** quinn her paketi ayrı küçük parça (~1,4 kB) olarak verir; parça başına iş parçacığı geçişi (diske yazma, hash) paket başına ~1 ms'e mal oldu ve hızı ~1 MB/sn'ye düşürdü. Dosya akışlarını okuyan Rust kodu `RecvStream::read_chunks` ile bir çağrıda en çok 64 parça alır, ≥ 1 MiB biriktirdikten sonra tek seferde yazma/hash iş parçacığına verir ve akış bitince (FIN) kalanı atmadan boşaltır. **Medya akışlarına (video/ses) bu birikim uygulanmaz**, orada parça gelir gelmez teslim edilir (gecikme).

**Dosyalar.** `mobile/native-src/quic-core/src/*.rs`, `examples/echo_client.rs`, `.../quic/{QuicCore,QuicManager,QuicSession}.kt`, `LanClient.kt` (adres erişimi), `src/test/.../QuicSessionStateTest.kt`.

**Testler (beklenen sonuç).**
- `cargo test`: doğrulayıcı (eşleşen `fp` geçer; tek bit farklı reddedilir); süreç içi loopback quinn sunucu/istemci echo; token çerçevelemesi; dosya akışı toplayıcısı (≥ 1 MiB'ta ve FIN'de boşaltır, baytlar eksiksiz ve sıralı, medya akışı toplamadan teslim eder). `cargo clippy -- -D warnings` temiz.
- JVM: `QuicSessionStateTest` (durumlar, zaman aşımları saf Kotlin).
- Cihaz: S24 → Mac listener (1.6): doğru `fp`+`tok` → echo; yanlış `fp` → `FpMismatch`; yanlış `tok` → `TokenRejected`; log'larda IP, port, `fp`, `tok` aranır, **bulunmaz**.
- `bun run lint` (log gizliliği) ve `npx tsc --noEmit` temiz.

**Bitti ölçütü.** Telefon, Mac'in offer'ına bağlanıp stream ve DATAGRAM ile echo yapabiliyor; yanlış `fp`/`tok` bağlantı kuramıyor. *(Sonuç, 2026-11-20: **geçti.** Rust `Client` kütüphanesi (JNI'dan bağımsız; `EventSink`, tek iş parçacığı + current-thread çalışma zamanı), `ErrorCode`, `ConnectParams`, kanal varint'i (1.5 `channels` vektörlerini de koşar), `ChunkBatcher`, `pin` uyuşmazlık bayrağı, ince JNI katmanı; Kotlin saf `QuicSession` (telefon kuralları), `QuicManager` (tek iş parçacığı, sahte taşıma), `QuicCore` cephesi. **Cihaz (Galaxy S24 Ultra ↔ Mac Debug uygulaması, LAN):** doğru → `request sent → offer received → connecting → connected → PASS echo` (~0,6 sn; oturum satırı + datagram + uni stream sayımı), `tamper fp` → `PASS FpMismatch`, `tamper tok` → `PASS TokenRejected`; QUIC log satırlarında adres/port, tüm günlükte parmak izi ve token şekli yok; Mac'in QUIC soketleri her koşudan sonra serbest. Sayılar: Rust 22→61 test (+2 örnek), selfadb JVM 109→161, Mac 263→268 (+5 üretim istemcisi entegrasyonu), bun 59, log-gizliliği 109 dosya temiz, `clippy` temiz. Mutasyonlar: Rust saf parçalar 15/16 (+2/2), `client.rs` 16/16 sonrası (K5/K6/K12 bkz. aşağı), JNI kayıt 4/4, Kotlin `QuicSession` 13/13, `QuicManager` 12/12; açıklanan eşdeğerler: toplayıcının büyük-parça kısayolu (aynı baytlar), token uzunluk kontrolü (son 32 bayt dönüşümüyle örtülü), `stream.finish()` (quinn düşürülen akışı örtük bitirir). **Testlerin yakaladığı gerçek hatalar:** (1) oturum akışı okuyucusu bağlantı kopunca göndericisini düşürüyor, bu kapalı kanal 'temiz bitiş' sayılıp `LinkLost` yerine `Closed(None)` raporlanıyordu (K5 + yeni FIN testi); (2) `close()` sonrası `wait_idle` olmadan CONNECTION_CLOSE yola çıkmıyor: istemcide `Client::close` bekliyor, test sunucusunda da gerekti (1.6 dersi); (3) 3 test eksiği (J6, J10, Q3) kapatıldı. **Plan metninden sapmalar (onaylı planda belirtilenler):** ikinci örnek `session_client.rs` + Swift `QuicProductionClientIntegrationTests`; tokio `sync,macros`, `bytes`, dev `rcgen`; Rust `QuicChannel` ve `channels` vektörleri; `pin` bayrağı; `PHONE_SUPPORTS_QUIC` yerine `QuicCore.isAvailable()`; BBR denenmedi (0.6'da koşulluydu); `accept_uni`/`StreamData`/toplayıcı yalnız Rust loopback'te sınandı (Mac'te uni gönderen yok; JNI'daki `onUniStream/onStreamData` dönüşümleri cihazda henüz çalıştırılmadı). **Plana göre sapma, cihaz testi tetikleyicisi:** servis dışa açık olmadığından `am start-foreground-service`/`am startservice` (`run-as` ile de) reddedildi; yerine yalnız **debug varyantına** giren dışa açık `QuicSelfTestReceiver` (`src/debug`) ve uygulamanın açık olması (dev client + Metro: servis ancak JS yüklenince ayağa kalkıyor). `mobile/scripts/quic-device-test.sh` üç senaryoyu ve gizlilik taramasını koşar. **Bulgular:** telefon günlüğünde `53125` zaten cihaz içi daemon köprüsünün portu, bu yüzden gizlilik taraması QUIC satırlarıyla sınırlı (parmak izi/token tüm günlükte aranır); Mac Debug (ad-hoc imzalı) sürümü mevcut eşleşme kaydını okuyabildi (kayıt değişmedi, son değişiklik 8 Kasım). **Bilinen boşluklar:** `ConnectionError::TimedOut` (30 sn boşta) sınıflandırması doğrudan sınanmıyor (el sıkışma zaman aşımı `Timeout` yolu sınanıyor); oturum yaşam döngüsü ve link izleme (LAN kopunca oturumu bitirme) 1.8'de.)*

### [x] 1.8 Oturum yaşam döngüsü, link izleme, UI kapısı

**Amaç.** Oturumun link durumuna bağlı güvenli açılıp kapanması ve özelliklerin `caps`'e göre görünmesi.

**Yapılacaklar.**
1. `q.req` geldiğinde aktif link LAN-direct değilse yanıt `q.reject {reason:"relay"}`; isteği yapan taraf kullanıcıya açık mesaj gösterir ("aynı Wi-Fi gerekli" ya da dosya için WS'ye düşme bilgisi — Faz 2 kuralı).
2. Telefonda `ConnectionManager` link değişimi (LAN → relay/yok): tüm QUIC oturumları kapatılır, en iyi çaba `q.end` gönderilir. Mac'te LAN peer düşünce dinleyici kapanır.
3. Mac tarafı debug menü: "QUIC test oturumu" (yalnız `#if DEBUG`); telefon tarafı `__DEV__` ekranında aynı test.
4. UI kapısı: `quicAvailable` (1.4) yoksa QUIC'e bağlı kontroller gösterilmez. Faz 1'de bu yalnız Diagnostics/dev ekranı.

**Dosyalar.** `ConnectionManager.kt`, `QuicManager.kt`, `RelayClient.swift`/`LanServer.swift` (link olayları), `Quic/QuicListener.swift`, dev ekranı.

**Testler (beklenen sonuç).**
- Birim: istek/link durum kombinasyonlarının tablosu (LAN+q1 → devam; relay → `q.reject relay`; `q1` yok → özellik gizli).
- Cihaz (elle): oturum sürerken telefonun Wi-Fi'ı kapatılır → iki uç ≤ 5 sn içinde kapanır, `lsof -iUDP:53125` boş; yalnız-relay yapılandırmada `q.req` açık mesajla reddedilir; **eski Mac sürümü** yeni JSON eylemleri hatasız yok sayar (log satırı, kilitleme yok).

**Bitti ölçütü.** Oturum link kopunca temiz kapanıyor, relay'de açık red mesajı veriyor, eski peer bozulmuyor. *(Sonuç, 2026-11-20: **geçti.** `QuicGate` (Swift + Kotlin, saf; `busy > relay > unsupported`, `visible` = LAN + `q1`, `outgoing` + `hidden`) ve `quic-control.json` **`gate` bölümü** (48 vaka, tüm doğruluk tablosu, iki dil aynı dosyayı koşar); iki `QuicSession` kuralı ona bağlandı. **Link kaybı:** Mac `RelayClient.onLanPeerLost` → `QuicServer.linkLost()` → `End.linkLost`; telefon `ConnectionManager(onLanLost)` (Wi-Fi kaybı, LAN istemcisi düşmesi, Mac adresi değişimi) → `QuicManager.linkLost()` → `End.LinkChanged`; ikisi de en iyi çaba `q.end` yollar, bağlantı ve dinleyiciyi bırakır. **Mac'ten başlatılan oturum** (Faz 2'nin temeli): telefon `autoAcceptKinds` (debug `echo`) için `q.accept` verir, `QuicServer.request`/`onStateChange`, Mac `#if DEBUG` 'QUIC test session' (Settings satırı + `open -a <Debug> linktomac://quic-test`), telefonda `QuicSelfTest.attach()`; telefon `__DEV__` Developer satırı (`getQuicStatus`, `runQuicSelfTest`), `QuicManager.lastOutcome` düz cümleleri. Sayılar: Mac 268→279, selfadb JVM 161→185, Rust 61, bun 59, log-gizliliği 109 dosya temiz, Release derlemesi temiz. Mutasyonlar: kapı Swift 6/6 + Kotlin 6/6, Mac link kaybı 4/4, telefon link kaybı 5/5, telefon Mac-asked 7/7, Mac request/durum 4/4, `QuicManager` çıktı cümleleri 6/6; testlerin kapattığı boşluklar: `closed(0)`/`connected()` korumaları, kapalı oturuma yazma, durum bildiriminin tekrarı. **Cihaz (S24 ↔ Mac Debug, 2026-11-20):** `basic` (echo, `FpMismatch`, `TokenRejected`) ✓; `macasked` ✓ ('Completed: the session was open and the phone closed it'); **`link`: telefonda Wi-Fi kapatılınca telefon oturumu 1,7 sn'de, Mac QUIC soketini 4,2 sn'de bıraktı (≤ 5 sn ✓)**, ama Mac süresi telefonun hücresel relay'i yeniden bağlamasına (~3,3 sn) bağlı: marj 0,8 sn, uçak modunda Mac QUIC'in 30 sn boşta süresine kalır (Mac telefona ping atmıyor; kalp atışı Faz 2); `relay` ✓ (Wi-Fi kapalıyken zorlanmış `q.req` → Mac `q.reject relay` → telefon `PASS Refused:relay`, zorlamasız deneme kapının açık mesajı); **`oldmac` ✓: kurulu v0.13.0 isteği yok saydı (telefon 10 sn sonra `PASS NoAnswer`, isteğin gönderildiği günlükte doğrulandı), kapı normal modda QUIC'i gizledi, Mac kilitlenmedi.** Her koşuda gizlilik taraması temiz. **Bulgular:** (1) Mac'in ilk el sıkışması (uygulama yeni açıldıktan sonra) bir kez 3,7 sn sürdü, sonrakiler ~0,15 sn (tek seferlik, açıklanmadı); (2) telefonun kendi kapatması Mac'e `q.end`'ten ÖNCE ulaşıyor, Mac `connectionLost` görüyor: debug testi her ikisini 'Completed' sayar; (3) `print` dosyaya yönlendirilince tamponlanır, Mac test çıktısı `NSLog`'a taşındı; (4) `QuicCore.close` Mac'e karşı ~2 sn `wait_idle` bekliyor (kullanıcıyı etkilemez, Faz 2'de `close_wait` kısaltılabilir); (5) **QUIC'ten bağımsız, mevcut davranış, düzeltilmedi:** telefonun Wi-Fi'ı kapatılıp açılınca uygulama Mac'i mDNS ile yeniden keşfetmiyor ve relay'de kalıyor (yalnız uygulama/servis yeniden başlatmak LAN'ı geri getiriyor, hatta bu oturumda o da çalışmadı: ağ kaynaklı olabilir); 1.8 kapsamında değil. **Plan metninden sapmalar (onaylı planda belirtilenler):** `QuicGate` + `gate` vektörleri; Mac'ten başlatılan oturumun telefonda (debug) otomatik kabulü; self-test `hold`/`force` kipleri ve betikte `link`/`relay`/`macasked`/`oldmac` senaryoları; `tryLan` host değişimi link kaybı sayıldı; geliştirici ekranı yeni ekran değil mevcut Developer bölümüne tek satır; 'açık mesaj' günlük/dev ekranı seviyesinde. **Ek:** Mac'te `linktomac://quic-test` debug URL yolu (betikten tetiklemek için).)*

### [x] 1.9 Tanılama ve log gizliliği

**Amaç.** QUIC durumunu Diagnostics raporuna eklemek; log gizliliği kuralını bozmamak.

**Yapılacaklar.**
1. `use-diagnostics.ts` / `build-report.ts`: QUIC bölümü (oturum açık/kapalı, RTT, kayıp). IP, port, token, fingerprint, `sid` yok.
2. `sanitize.ts`: IP:port ve 64 hex (fp) kalıplarını temizler; `KnownValues`'e QUIC değerleri gerekmiyor (zaten loglanmaz).
3. `scripts/check-log-privacy.mjs`: yasaklı enterpolasyon adlarına `tok`, `fp`, `port`, `sid` eklenir; `check-log-privacy.test.mjs` bunlar için olumsuz test içerir.

**Dosyalar.** `mobile/src/features/diagnostics/{build-report,use-diagnostics,sanitize}.ts`, ilgili `*.test.ts`, `mobile/scripts/check-log-privacy.{mjs,test.mjs}`.

**Testler (beklenen sonuç).** `bun run test`: raporda QUIC bölümü var ve hassas değer içermiyor; sanitizer örnek satırdaki IP:port/fp'yi temizliyor; kötü bir log satırı (`${tok}`) `check-log-privacy` tarafından yakalanıyor. `bun run lint` ve `npx tsc --noEmit` temiz.

**Bitti ölçütü.** Rapor QUIC durumunu gösteriyor, hassas veri sızmıyor, kural otomatik denetleniyor. *(Sonuç, 2026-11-21: **geçti.** Log tarayıcısına `QUIC_FORBIDDEN` (`tok`, `fp`, `port`, `sid` + `offer`, `fingerprint`, `certFingerprint`, `sessionId`, `hostAddress`, `lanHost`, `fpHex`, `tokB64`) eklendi, **yalnız Kotlin/TS'e** bağlı (Java daemon QUIC'siz; `ClipboardAgent.java`'ya dokunmak dex asset'ini bayatlatırdı); iki eski `port` satırı gerekçeli `log-privacy: ok` aldı. Sanitizer'a açık 64-hex ve UUID kuralları (büyük/küçük harf, rakam şartı yok); çıplak `port=N` bilerek **temizlenmiyor** (loopback köprü hataları okunur kalsın). Rapora "QUIC data plane" bölümü + enum-only özet satırı; `getQuicStatus` artık `rttMs/lostPackets/congestionEvents` (oturum açıkken sayı, yoksa `null`) taşıyor. Ek (planda yok): Mac'te `QuicLogPrivacyTests` (Quic/ kaynaklarında enterpolasyonlu ya da gizli adlı log çağrısı yasak), debug `QUIC_STATUS` eylemi ve `quic-device-test.sh status`. Testler: bun 59→106, selfadb JVM 185→190, Mac 279→286, Rust 61 (değişmedi); mutasyonlar tarayıcı 7/7, sanitizer 6/6, rapor 8/8, Kotlin istatistik 5/5, Mac 5/5 yakalandı (ikisi önce hayatta kaldı → test eklendi). Cihaz (S24 Ultra, Debug Mac): boşta `Idle` + `null`; tutulan oturumda `Connected` + gerçek sayılar; Wi-Fi kapanınca sayılar `null`; gizlilik taraması temiz. **Dürüst not:** RTT, quinn'in boşta bir bağlantıda düzleştirilmiş değeri; aynı LAN'da `ping` 19–32 ms iken 76–81 ms, ilk örnek bir kez 1509 ms okundu — Mac'in gecikmeli ACK'i/boşta örnekleme yüzünden fark ediyor olabilir, bir ping gibi okunmamalı. Ölçütün gereği (sayı geliyor, oturum bitince siliniyor) sağlandı; yük altında doğruluk Faz 6'da yeniden bakılacak. **Rapor ekranının gözle bakılması** (Settings ▸ Send diagnostics önizlemesi) yapılmadı: UI test altyapısı yok, yalnız saf `buildReport` testleri var.)*

### [x] 1.10 Dokümantasyon güncellemesi (Faz 1)

**Yapılacaklar.** `mobile/CLAUDE.md` (modül dosya tablosu: `QuicCore`, `QuicManager`, `QuicControl`; `cmd` artık iki yönlü), `mac/CLAUDE.md` (`Quic/` dosyaları, `RelayClient.sendCommand`, `handleCommand` JSON eylemleri), kök `CLAUDE.md` (invariants: `cmd` iki yönlü ve JSON eylemler, `caps`), `protocol-vectors/README.md`, `TECHNICAL.md` §5 (kontrol eklemeleri; tam bölüm §5.6 Faz 6.11'de).

**Testler (beklenen sonuç).** Değişen her kod yoluna karşılık gelen CLAUDE.md satırı güncel; dosya adı/satır atıfları gerçek (grep ile doğrulanır).

**Bitti ölçütü.** Dokümanlar kodla uyumlu. *(Sonuç, 2026-11-21: **geçti.** `TECHNICAL.md`'ye kısa bir **§5.6 "QUIC data plane — Phase 1: control and session"** eklendi (Faz 6.11 aynı bölümü tam sürümle değiştirecek; başındaki durum notu bunu söylüyor); §1 tablosu, §4.1 (`cmd` artık `lock` + JSON `q.*`), §5 girişi, §10 (QUIC log adları, Mac ikizi, sanitizer şekil kuralları), §12 (Rust/cargo-ndk, `quic-it.sh`, `quic-device-test.sh`) ve Appendix file map güncellendi. `protocol-vectors/README.md`: `quic-control.json` bölümü (altı üst-düzey anahtar, vaka türleri ve sayıları, kimin koştuğu, `{PAD}` kuralı, Gradle `inputs.dir` uyarısı). Yerel (gitignore'da, commit'e girmez) `CLAUDE.md` / `mobile/CLAUDE.md` / `mac/CLAUDE.md`: kök dosyaya `quic-core` tablo satırı, QUIC komutları ve `cmd` iki yönlü + `q.*` + `caps` + kapı + log gizliliği invariant'ı; üç bayat cümle düzeltildi (`PHONE_SUPPORTS_QUIC is false`, artık var olmayan `onQuicAction`, `onQuicControl unset until stage 1.6`), ölü bir tasarım dokümanı atfı kaldırıldı. Doğrulama: scratchpad betiği (commit'lenmedi) dokümanlardaki dosya/yol atıflarını, 41 sembolü kaynakta, görece bağlantıları, vektör bölüm adlarını/vaka sayılarını ve §5.6'daki sayıları (5/30/30/60 s, 10/12 s, keep-alive 5 s, 4 aday, port 53125, ALPN, 4096) kod sabitleriyle karşılaştırıyor ve bayat cümle desenlerini arıyor: **0 sorun**; bilerek bozulmuş girdilerde (olmayan dosya, yanlış sayı, yanlış vaka sayısı) **kırmızı**. Kod değişmedi (`git diff` yalnız `*.md`, bun 106 yeşil). README ve RoadMap'e dokunulmadı, diyagram eklenmedi.)*

### [x] 1.11 Faz 1 genel testi

**Beklenen sonuç.** Tüm bileşen testleri (tabloda) geçer. Uçtan uca senaryo: (1) Mac → telefon ve telefon → Mac `cmd` relay'de ve LAN'da çalışır; (2) Mac test oturumu ister, telefon offer ile bağlanır, stream ve DATAGRAM echo geçer;
(3) relay'deyken istek açık mesajla reddedilir; (4) yanlış `fp` ya da `tok` ile bağlantı kurulamaz; (5) eski sürüm uygulama yeni eylemleri hatasız yok sayar; (6) mevcut özellikler (pano, bildirim, SMS, kilit, pil, medya, dosya) regresyonsuz. *(Sonuç, 2026-11-21: **geçti.** **Paketler (taze, tek koşuda):** Mac **286** (entegrasyon dahil, atlanan yok), `quic-it.sh --release` 23 entegrasyon testi + "debug echo Debug'da var, Release'de yok", selfadb JVM **190** (2 atlanan = elle kanıt, `cleanTest` sonrası), bun **106**, `bun run lint` (log-privacy 109 dosya temiz) ve `tsc` temiz, Rust **61** + `clippy -D warnings` (`--all-targets` dahil) temiz, relay `typecheck` temiz (`server/` `main`'e göre 0 dosya), release manifest'te `QuicSelfTestReceiver` yok (debug manifest'te 1: olumlu kontrol; manifest girdisi değişmediği için görev dosyayı yeniden yazmadı). `libquic_core.so` kaynaktan eskiydi, `build-so.sh` ile yeniden üretildi. **Cihaz (S24 Ultra, Debug Mac):** (1) `cmd` iki yönlü: LAN `basic` (telefon `q.req` → Mac `q.offer`) + `macasked` (Mac `q.req` → telefon, `Completed: the session was open and the phone closed it`), relay `relay` (Wi-Fi kapalı: telefonun zorlanmış `q.req`'i relay'den, Mac'in `q.reject relay`'i relay'den döndü); (2) `PASS echo` (oturum satırı + 64 bayt datagram + Mac'in saydığı uni stream, `QuicSelfTest` kaynağından teyit); (3) `PASS Refused:relay` + sade mesaj; (4) `PASS FpMismatch`, `PASS TokenRejected`; (5) `oldmac`: kurulu v0.13.0 Mac yok saydı, `PASS NoAnswer`, kilitlemedi; (6) betikle Mac→telefon pano (26 karakter), LAN auth, SMS geri doldurma logu; elle (kullanıcı): telefondan Mac'e pano, bildirim yansıması, iki yönlü dosya, pil/mesafe satırları, medya **çalıştı**. Link kaybı: telefon oturumu **1.8 s**, Mac soketi **2.9 s** (sınır 5 s). Her senaryonun gizlilik taraması temiz. **Dürüst notlar / doğrulanmayanlar:** (a) uzaktan **kilit** cihazda sınanmadı (kararınız; `CommandFrameTests` + `CmdReceiveTest` + çapraz-dil kanıtı); (b) ters yön eski sürüm (yeni Mac + eski telefon) denenmedi; (c) medya: telefonda müzik başlatınca Mac'te hemen görünmedi, telefonda "Mirror media" kapat-aç yapınca geldi — Faz 1 medya koduna (`MediaMirror`, `MediaState`, Mac medya yolu) hiç dokunmadı (`git diff main` ile doğrulandı), bu yüzden ön-mevcut olduğu varsayılıyor ama araştırılmadı; (d) **mDNS yeniden-keşif sorunu** burada da görüldü: `link`'ten sonra telefon Mac'i bulamadı, uygulamayı yeniden başlatma, yeniden kurma ve Mac'i yeniden başlatma da çözmedi (Mac Bonjour'u yayınlıyor, ping 22–25 ms); `LanDiscovery.kt`'ye Faz 1'de yalnız bir log açıklaması eklendi, ama `main`'de bisect edilmedi. Sonuç olarak `status` senaryosu 1.11'de **yeniden koşulamadı** (1.9'da aynı kodla cihazda geçmişti); `relay` ve `oldmac` LAN gerektirmediği için koştu. Not: ilk `basic` denemesi Mac yeni açıldığı için ("q1 henüz bilinmiyor") ve `macasked` Debug Mac göreli yolla başlatıldığı için başarısız oldu; ikisi de kurulum hatasıydı, düzeltilince geçti.)*

---

## [x] Faz 2 — LAN'da sınırsız dosya transferi

Dosya özelliğinin kullanıcıya görünen her şeyi (Files ekranı, geçmiş, bildirimler, dürüst alındı bilgisi, klasörler, resume)
aynen kalır; yalnızca LAN'da taşıma katmanı değişir. Büyüklük: **M**. Bağımlılık: Faz 0 kapıları ("10 GB hız", "MediaStore
doğrudan yazma", "kalıcı kimlik") ve Faz 1. Bu üç kapı **geçti** (0.12); "10 GB, LAN WS'den yavaş değil" 1 GiB medyanlarıyla doğrulandı (QUIC 2,0× ve 1,4×), 10 GB'ta WS ölçülemedi.

**Ön koşul notu (2026-11-21, Faz 1 sonrası): LAN bulma sağlamlaştırıldı.** QUIC oturumu LAN-direct bağlantıya bağlı; telefonun Mac'i LAN'da hiç bulamaması (kampüs Wi-Fi'ında mDNS multicast'i düşüyor: telefonun NSD'si 6 sorgu yollayıp 0 servis buldu, Mac ise yayında) Faz 2'yi engellerdi. Çözüm (`fix/lan-rediscovery`): (1) servis aynı anda **iki** `ConnectionManager` açıyordu (kilitsiz `conn`), ikisi Mac'in tek-eşli LAN sunucusunda birbirini düşürüp saniyede bir yeniden bağlanıyordu (10 sn'de 9 kimlik doğrulama, tekrar eden SMS geri doldurma) → `ConnectionHolder`; (2) son bağlanan Mac adresi saklanıp Wi-Fi gelince mDNS'ten önce deneniyor; (3) Mac adreslerini `stat.lan` ile duyuruyor (`protocol-vectors/stat-lan.json`), telefon relay'den öğrenip bağlanıyor; (4) mDNS yaşam döngüsü loglanıyor. Cihazda: `rejoin` 3/3 (LAN Wi-Fi'dan 4,0–4,1 sn sonra, dalgalanma yok), `nomdns` (mDNS kapalı: Mac'in duyurusuyla ve hatırlanan adresle LAN geldi). Doğrulanmadı: ağdaki multicast kaybının tam nedeni (Mac'e `tcpdump` istendi, sonuç gelmedi; telefon tarafı kanıtı yeterli) ve doğal 'mDNS sessiz' durumunun yeniden üretilmesi (testler anahtarla simüle etti).

### [x] 2.1 Taşıma seçimi

**Amaç.** Her dosya için hangi yoldan gideceğini tek yerde, saf bir fonksiyonla belirlemek.

**Yapılacaklar.** Karar tablosu (Swift ve Kotlin'de aynı mantık, vektörle sabit):

| Durum | Yol | Boyut sınırı |
|---|---|---|
| LAN-direct + karşı taraf `q1` bildiriyor | QUIC, dosya başına bir bidi stream | Yok (boş alan kontrolü) |
| Relay ya da eski peer | Mevcut WS `file` yolu (§5.4) | 1 GiB, değişmez |
| Pano görselleri | Her zaman mevcut WS yolu | Tek frame |

Ek durum: relay'deyken 1 GiB'tan büyük dosya → "LAN bekleniyor" (2.8). Fonksiyon: `FileTransportChoice.choose(link:, peerCaps:, size:, isClipboardImage:) -> .quic | .ws | .waitForLan | .tooLarge`.
Mevcut gönderici giriş noktaları (Mac `FileSender`, Android `sendAsFile`) dosya başına bu fonksiyonu çağırır; WS yolu **değişmez**.

**Dosyalar.** `mac/Sources/LinkToMac/Quic/FileTransportChoice.swift`, `.../quic/FileTransportChoice.kt`, `protocol-vectors/quic-control.json` (karar tablosu bölümü), iki platformda test.

**Testler (beklenen sonuç).** Aynı vektörle Swift ve Kotlin: tüm kombinasyonlar (link × caps × boyut × pano) tablodaki sonucu verir; 1 GiB sınırı tam eşikte (1 GiB WS, 1 GiB+1 bayt `waitForLan`) doğru. Mevcut `FileSender`/`AckWindow`/`FileFrame` testleri değişmeden geçer.

**Bitti ölçütü.** Yol seçimi tek fonksiyonda, iki platformda eş. *(Sonuç, 2026-11-24: **geçti.** `FileTransportChoice.choose(link:peerCaps:size:isClipboardImage:)` Swift (`mac/Sources/LinkToMac/Quic/`) ve Kotlin (`…/quic/`) ikizi; kurallar (ilk eşleşen): pano görseli `.ws`; LAN-direct + `q1` peer `.quic` (sınırsız, boyut bilinmese de); bilinmeyen boyut `.ws`; ≤ 1 GiB `.ws`; üstünde relay + `q1` `.waitForLan`, diğer her şey `.tooLarge` (eski peer'de LAN beklemek işe yaramaz). `quic-control.json`'a `transport` bölümü (72 vaka, tam çapraz çarpım: 2 link × 3 caps × 6 boyut × 2 tür; tam eşik `L` ve `L+1`; vakalar uygulamadan bağımsız bir oracle'dan üretildi) ve `constants.ws_file_limit_bytes`; iki test paketi de tamlığı (72, tekrar/eksik yok) ve Swift `FileFrame.maxTransferBytes` ile Kotlin `FileFrame.MAX_TRANSFER_BYTES`'ın bu sabite eşit olduğunu doğruluyor ("eşit olmak zorunda" sözleşmesi ilk kez makineyle korunuyor). Plan metninde olmayan küçük ara katman: `effective` (`.quic` → `.ws`, `quicFilesServed = false`, 2.5'te açılacak) ve `logWord`; giriş noktaları (Mac `RelayClient.startBatch`, Android `sendAsFile`) kararı **yalnız sabit kelimelerle loglar**, mevcut boyut korumaları ve davranış aynı. Testler: Mac 293 → 302, selfadb JVM 230 → 239, bun 127 → 128; mutasyonlar Swift 10/10 ve Kotlin 9/9 yakalandı. Cihaz duman testi (50 MB, LAN, `q1` bilinen): telefon logu `files: transport choice quic, using ws`, dosya WebSocket'le (80 parça) gitti ve alındı. **Doğrulanmadı:** Mac tarafındaki `startBatch` log satırı cihazda görülmedi (Mac'ten gönderim arayüzden yapılıyor); davranış değişmediği için saf testler ve derleme yeterli sayıldı.)*

### [x] 2.2 QUIC dosya akış protokolü + vektörler

**Amaç.** Dosya başına bir bidi stream üzerinden başlık → `have` → ham bayt → sonuç.

**Yapılacaklar.**
1. **Karar (onaylandı, 2026-11-14):** dosya bidi stream'i de aynı tip varint'iyle (`0x01`) başlar; `0x02` ekran ve `0x03` kamera uni stream'lerdir. Referanstaki "Kanallar" bu karara göre yazıldı.
2. Gönderen bidi stream açar: `varint 0x01`, ardından başlık: `u16 BE uzunluk ‖ JSON` — §5.4 başlığının aynısı (`name`, `dir`, `mime`, `id`) + `size` + `mtime`.
3. Alıcı başlığı doğrular (2.3/2.4 kuralları) ve aynı stream'de `u16 BE ‖ {"have": <bayt>}` ile cevap verir (yeni dosyada 0); reddederse `{"ok":false,"err":"space|busy|bad-id|write|too-many"}` yazıp stream'i kapatır.
4. Gönderen `have` kadar atlayıp ham baytları yazar ve gönderme yönünü kapatır. QUIC güvenilir ve sıralı olduğundan chunk, ack penceresi ve pacing yoktur.
5. Alıcı dosya son yerine taşındıktan **sonra** `{"ok":true}` yazar; ancak o zaman "gönderildi" gösterilir. Yazılamazsa `{"ok":false,"err":…}`.
6. Alan sınırları: `name` ≤ 200 bayt (mevcut sanitizer), `dir` mevcut `sanitizeDir`, `id` tam 8 küçük harf hex (`^[0-9a-f]{8}$`), `size` ≥ 0.
7. **Mac gönderirken sunucu başlatan stream (0.3 bulgu 4, kullanıcı onaylı):** Network.framework sunucusunun ilk `NWConnection(from: group)` stream'i kimlik 1 değil **5** alır; kimlik 1'i çerçeve grup için kendisi tutar ve karşı taraf onu **veri taşımayan fazladan bir sunucu başlatan bidi stream** olarak görür (quinn `accept_bi` onu ilk sırada verir). Telefon (alıcı) kabul ettiği her sunucu başlatan stream'i ilk bayt tipinden (`0x01`) tanır; bayt taşımayan stream'leri **yok sayar** ve onların zaman aşımını beklemez (stream başına kısa bir ilk-bayt süresi, öneri 2 sn, o sırada gerçek stream'ler paralel işlenir). Bu, yalnız Mac'in başlattığı stream'leri etkiler; telefonun başlattığı stream'ler (ekran, ses, kamera, telefon → Mac dosya) etkilenmez.

**Dosyalar.** `Quic/QuicFileStream.swift`, `.../quic/QuicFileStream.kt`, `quic-core/src/file.rs`, `protocol-vectors/quic-control.json` (dosya akışı bölümü).

**Testler (beklenen sonuç).** Vektörler (başlık/`have`/sonuç baytları, geçersiz `id`, taşan `name`, `size` uyuşmazlığı) Swift, Kotlin ve Rust testlerinde aynı sonuçları verir.
Süreç içi quinn loopback testi: küçük dosya, `have` ile atlayan dosya, reddedilen dosya (hash ve bayt sayıları doğrulanır). Fazladan boş sunucu başlatan stream'i simüle eden test: boş stream yok sayılır, ardından gelen gerçek dosya stream'i doğru işlenir ve boş stream gerçek stream'i geciktirmez.

**Bitti ölçütü.** Dosya akışının her baytı vektörle sabit, üç uç tutarlı. *(Sonuç, 2026-11-24: **geçti.** Protokol (plan metnindeki gibi): `0x01` ‖ başlık mesajı → `{"have":N}` ya da ret → tam `size − have` ham bayt + gönderme yönü kapanır → `{"ok":true}` yalnız dosya yerine taşındıktan sonra. **Üç dilde aynı bayt:** Swift `QuicFileStream.swift`, Kotlin `quic/QuicFileStream.kt`, Rust `quic-core/src/file.rs`; `quic-control.json`'a `file_stream` bölümü (**140 vaka**: başlık encode 9 / parse 71, have 23, result 14, encode 11, body_length 7, finish_verdict 5) + `constants` (`file_header_max_bytes` 4096, `file_name_max_bytes` 200, `file_mime_max_bytes` 255, `file_first_byte_timeout_ms` 2000, `file_size_max` 2^53−1); vakalar bağımsız bir Python oracle'dan; her üç test paketi aynı vakaları koşuyor, başlık çözücü baytlar **her noktadan bölünerek** ve bayt bayt beslenerek aynı sonucu veriyor (erken karar son karar). **Rust sürücüleri:** `classify_incoming` (ilk bayt(lar)ı okur: `File`/`Other`/`Ignored`; 2 sn içinde ilk bayt gelmeyen ya da baytsız biten stream yok sayılır), `send_file` (başlık, `have`, atla, gövde, kapat, makbuzu bekle), `receive_file(recv, send, seed, accept, finalize)` (`ok:true` yalnız `finalize` dosyayı yerine koyduktan sonra; kısa/uzun akış `size`, yazamayan disk `write`); **20 loopback testi gerçek quinn stream'leriyle** (küçük/8 MiB+ dosya, boş dosya, `have` ile atlama ve `have = size`, `space/busy/too-many` retleri, geçersiz id ve bozuk başlık, kısa/uzun akış, yazamayan disk, taşınamayan dosya, `ok`'un finalize'dan önce gelmemesi, kaynak çok kısa, bağlantının ortada kopması, boş sunucu başlatan stream ve yanındaki gerçek stream). **Plan metnine eklenenler (onaylı):** iki ek hata kodu `bad-header` ve `size`; `mime` ve `mtime` zorunlu; `name` > 200 bayt reddedilir (sanitize edilmez); başlık üst sınırı 4096; `serde_json` normal bağımlılık (std) ve `tokio` `io-util`. Testler: Mac 302 → 312, selfadb JVM 239 → 249, Rust 61 → 91, bun 128 → 129; clippy `-D warnings` temiz. Mutasyonlar **Swift 13/13, Kotlin 13/13** (biri org.json'un JVM'de ondalıkları `BigDecimal` döndürmesi yüzünden `Number` olarak yeniden yazıldı), **Rust 15/15**. `.so` 2 335 320 → 2 339 416 bayt (**+4 KB**): `serde_json` henüz hiçbir JNI yolundan çağrılmadığı için bağlayıcı atıyor; gerçek maliyet kod 2.3/2.5'te bağlanınca ölçülüp raporlanacak. Cihaz duman testi (50 MB, LAN): dosya hâlâ WebSocket'le gitti (`transport choice quic, using ws`, 80 parça), alındı, hata yok. **Dürüst notlar:** (a) FIN'siz ve veri taşımayan boş sunucu başlatan stream'i quinn'le simüle edemedim (quinn veri ya da FIN olmayan stream'i karşıya duyurmuyor; Network.framework'ünkü duyuruluyor): FIN'li boş stream gerçek quinn'le, asılı sessiz stream `tokio::io::duplex` ile (süre ≥ eşik, gerçek stream'i geciktirmiyor) test edildi; gerçek Mac'le bu durum 2.4'te görülecek. (b) Sürücüler hiçbir üretim yoluna bağlı değil (alıcı 2.3/2.4, gönderen 2.5); `FileTransportChoice.quicFilesServed` `false` kaldı.)*

### [x] 2.3 Android alıcı: doğrudan MediaStore yazımı, id doğrulama, boş alan, bitiş

**Amaç.** Android'de QUIC ile gelen dosyayı güvenle yazmak ve bitirmek. *(Yeniden yazıldı, kullanıcı onaylı 2026-11-19, 0.10 sonucu: eskiden dosya önce `noBackupFilesDir/inbox/<id>.qpart`'a yazılıp bitişte Downloads'a kopyalanacaktı (`FileInbox.kt:208`, 2× disk, 10 GiB'ta +25 sn). Artık veri baştan sona **doğrudan** `IS_PENDING=1` MediaStore girdisine yazılır; bitiş kopyası ve 2× alan rezervasyonu yoktur.)*

**Yapılacaklar.**
1. **Yarım dosya = MediaStore bekleyen girdisi.** `MediaStore.Downloads` altında `RELATIVE_PATH = Download/Link to Mac[/<dir>]`, `IS_PENDING=1`, `DISPLAY_NAME` = temizlenmiş **son ad** (ad çakışmasını MediaStore çözer). Yazma `openFileDescriptor(uri, "rw")` + `FileChannel.position(offset)` ile ≥ 1 MiB bloklarla yapılır (0.10'da ölçülen yol). `cacheDir`'e ve `noBackupFilesDir`'e **veri yazılmaz**; WS yolu (`in-<id>` temp, `cacheDir`) bugünkü gibi kalır.
2. **Kayıt defteri (`PendingJournal`).** `id → {MediaStore satır no, ad, dir, size, başlangıç, son etkinlik}`, `noBackupFilesDir/inbox/journal.json` (Auto Backup dışı), atomik yazım (tmp + yeniden adlandırma). Düz Kotlin sınıfı, JVM'de test edilir. `id` yazılmadan önce `^[0-9a-f]{8}$` ile doğrulanır, uymayan reddedilir (`bad-id`); bu kez `id` dosya adı olmadığı için doğrulama yalnız kayıt defteri anahtarını korur.
3. **Resume (`have`).** Aynı `id` için kayıt defteri kaydı varsa satır **doğrulanır**: satır var, `IS_PENDING=1`, `OWNER_PACKAGE_NAME` bizim paket (başka uygulamanın satırı eşleşmez). Gerçek uzunluk `statSize`'tan alınır (SIZE sütununa güvenilmez). `have = floor(uzunluk / 1 MiB) × 1 MiB` (0.10: yırtık son blok yeniden yazılır, aşağı yuvarlamayla resume bayt bayt doğru). Satır yoksa ya da bekleyen değilse kayıt silinir, `have = 0` ile yeni girdi açılır.
4. **Boş alan:** `size − have` + sabit pay (**64 MiB**; 0.10'da her 10 GiB yazma boş yeri tam 10,7 GB düşürdü, sapma görülmedi, pay ayarlanabilir). Yetmezse stream `{"ok":false,"err":"space"}` ile kapanır. Eski ara kural `(size − have) + size` **kalktı**.
5. **Bitiş:** veri tam yazılıp `force(false)` yapıldıktan sonra `IS_PENDING=0` güncellemesi (0.10'da ~anında); dosya boyutu başlıktaki `size`'a eşit olmalı. Başarılıysa kayıt defteri kaydı silinir ve `{"ok":true}` **yalnız bundan sonra** yazılır. Başarısızsa `{"ok":false,"err":"write"}`, bekleyen girdi ve kayıt **korunur** (resume için). Geçmiş ve bildirimler mevcut yoldan (`FileHistory`, `postReceivedNotification`), URI olarak bitmiş satırın URI'si.
6. **Kendi bekleyen girdilerini temizleme (0.10 bulgu 88–90).** MediaStore `DATE_EXPIRES`'ı bu cihazda ayarlanamaz ve yenilenemez (**sabit 7 gün**), terk edilmiş bir bekleyen girdi Dosyalar'da görünmeden 7 güne kadar yer kaplayabilir. Bu yüzden uygulama kendisi temizler: (a) servis açılışında ve her kesin başarısız / iptal sonrasında sorgu `QUERY_ARG_MATCH_PENDING` + `OWNER_PACKAGE_NAME` = bizim paket + `IS_PENDING=1` + `RELATIVE_PATH` `Download/Link to Mac%`; (b) kayıt defterinde **olmayan** veya son etkinliği **6 saatten eski** olan satırlar silinir (6 saat = 2.6'daki QUIC yarım dosya süresi; süre sahipliği artık `DATE_EXPIRES`'ta değil bizde); (c) başkasının satırlarına ve bekleyen olmayan dosyalara dokunulmaz. (2.6 madde 6'daki "yarım dosyalar sessizce silinmez" kuralının Android karşılığı 2.6'da yeniden ele alınır; bkz. sondaki "Açık plan netleştirmeleri".)
7. Alıcı sınırları: en fazla 2 eş zamanlı transfer (aşılırsa `too-many`), mevcut ad ve klasör temizleyicileri.
8. **Yazma toplu yapılır (0.6 bulgusu, onaylı 2026-11-15):** gelen veri 1.7 madde 7'deki toplayıcıdan ≥ 1 MiB'lık bloklarla bekleyen girdinin fd'sine yazılır ve akarken SHA-256 hesaplanıyorsa aynı bloklar üzerinden hesaplanır; paket başına ayrı yazma/iş parçacığı geçişi yapılmaz. (Resume sonrası SHA-256 için önek yeniden okunur; 0.10'da geri okuma 10 GiB'ı sorunsuz doğruladı.)

**Dosyalar.** `FileInbox.kt` (QUIC alıcı yolu), `ClipForegroundService.kt`, `quic/QuicFileReceiver.kt`, `quic/PendingJournal.kt`, `quic/MediaStorePending.kt` (MediaStore işlemleri, 0.10 spike'ındaki `MediaStoreOps` temel alınır), `src/test/.../QuicFileReceiverTest.kt`, `PendingJournalTest.kt`.

**Testler (beklenen sonuç).** JVM (geçici dizinle, sahte MediaStore ve boş alan sağlayıcısıyla): geçersiz `id` reddedilir; kayıt defteri atomik yazılır ve yeni örnekte geri kurulur; `size − have` + pay kuralı sınırda doğru (yetmeyen reddedilir, yeten geçer; eski `+ size` kuralı artık gerekmez); `have` 1 MiB'a **aşağı** yuvarlanır (0, tam blok, blok−1, blok+1); bitişte `IS_PENDING=0` çağrılır, kayıt silinir ve `{"ok":true}` yalnız bundan sonra döner; bitiş güncellemesi başarısızsa `{"ok":false,"err":"write"}` ve girdi korunur; satır silinmiş / bekleyen değil / başka paketin ise kayıt düşer ve `have = 0`; temizleyici yalnız kendi, kayıt defterinde olmayan ya da 6 saatten eski bekleyen satırları siler (enjekte saat; başkasının ve bekleyen olmayan satıra dokunmaz); üçüncü eş zamanlı transfer `too-many`; Mac'in başlattığı stream'de önce gelen boş (kimlik 1) stream yok sayılır ve gerçek dosya stream'i işlenir (2.2 madde 7). Mevcut `FileInboxTest`/`FileSinkTest` değişmeden geçer.
Cihaz: 2 GB dosya telefona gelir, **bitişte ek kopya süresi yok**, Downloads'ta görünür, SHA-256 eşit, aktarım sırasında telefonun boş yeri yalnız dosya boyu kadar düşer (2× değil); aktarım ortasında uygulama `kill -9` ile öldürülür, yeniden başlayınca bekleyen girdi bulunur ve devam edilir. Rust birim: parça parça gelen veri ≥ 1 MiB'lık toplu yazmalara dönüşür, son kalan FIN'de yazılır, dosya baytları eşit.

**Bitti ölçütü.** Android alıcı QUIC dosyasını doğrudan MediaStore'a yazıp doğru ve güvenli bitiriyor; yarım dosyalar 2× alan ve bitiş kopyası olmadan resume ediliyor; terk edilmiş bekleyen girdiler uygulama tarafından temizleniyor. *(Sonuç, 2026-11-25: **geçti.** **Rust:** `receive_file` async `accept`/`finalize` kapanışlarıyla çalışıyor ve gövdeyi `ChunkBatcher` ile ≥ 1 MiB bloklarla yazıyor; `client.rs` Mac'in başlattığı bidi stream'leri kabul ediyor (`FileOffer` → `Client::file_decide(Accept{have, file}|Refuse)` → gövde yazılır, `sync_data`, `FileWritten` → `Client::file_finish` → ancak sonra `ok`); **her teklif tam bir `FileWritten` ya da `FileFailed` ile biter**; geç gelen yanıtın dosyası kapatılır (sızmaz); en çok 8 bekleyen teklif (`too-many`); karar 10 sn, bitiş onayı 30 sn (aşılırsa `busy`/`write`). JNI: `onFileOffer/Written/Failed`, `nativeFileDecide/Finish`. **Kotlin:** `QuicFileReceiver` (kurallar), `PendingJournal` (`<noBackupFilesDir>/inbox/journal.json`, atomik), `MediaStorePending` (`PendingStore` + gerçek MediaStore), `QuicFileInbound` (olayları tek iş parçacığına alır, yanıtları çekirdeğe geri verir), servis bağlantısı (geçmiş + bildirim WS yoluyla ortak `recordSavedFile`, açılışta temizleyici). **Testler:** Rust 91 → 112 (gerçek quinn stream'leriyle 23 loopback + 12 client dosya testi + 2 yardımcı + 4 JNI + toplu yazma), JVM 249 → 297 (journal 9, receiver 28, inbound 10, manager 3, numara/id sabitleri 2), Mac 312 (değişmedi), bun 133, `clippy -D warnings` temiz, log-gizliliği lint'i temiz. **Mutasyonlar:** Kotlin **22/22** yakalandı; Rust 15 mutantın 13'ü yakalandı, 2'si hayatta: `sync_data`'yı atlamak (dayanıklılık ana makinede gözlenemez) ve `run()`'ın dosya görevlerini `Closed`'dan önce bekleyen koruması (ana makinede dosya görevi zaten önce raporluyor; zamanlayıcı kararı olduğundan bir test zorlayamıyor). İlk koşuda 5 hayatta kalan test zayıflığı bulundu (busy süresi, STOP kodu, olay sırası, geç yanıt) ve güçlendirildi. **Cihaz (Galaxy S24 Ultra ↔ Mac Debug, kampüs Wi-Fi, Mac'in Debug göndericisi):** 64 MB: doğru SHA-256, `PUSHED ok`; 1 TB isteği `space` ile reddedildi ve satır kalmadı; geçersiz id `bad-id`; **2 GB: SHA-256 doğru, Mac'in süresi ile telefonun kabul→yayın süresi arasında 0,06 sn fark (bitişte ek kopya adımı yok), boş yer en çok 1982 MB düştü (dosya 1953 MiB: 2× değil), 207,8 sn (~10 MB/sn: plan 0.7'de aynı ağ için ölçülen 10–25 MB/sn aralığında)**; **`kill -9`: ~211 MB'ta öldürüldü, servis yeniden başlatıldı, aynı dosya yeniden itildi: `have=211812352` (tam 202 MiB), kalan 812 MB 61,7 sn'de geldi, SHA-256 doğru**. `.so` 2 335 320 → 2 513 664 bayt (+178 KB; dosya kodu, `serde_json` ve `tokio` `fs` artık gerçekten bağlı). **Plan metnine eklenenler (onaylı):** (1) Mac'te yalnız `#if DEBUG` bir test göndericisi (`PUSH` oturum satırı → `pushTestFile`), cihaz testi için; Release ikilisinde yok (Release'te `PUSHED`/`debug echo` dizeleri 0, Debug dylib'inde 3/1); (2) kayıt defterinde olmayan bekleyen satıra 1 saatlik yaş koşulu (WS kaydı sürüyor olabilir); (3) `receive_file` async kapanışlar; (4) `FileWritten` bayt sayısı taşımıyor (Kotlin `statSize` ile bakar); (5) SHA-256 akarken hesaplanmıyor (plan 'hesaplanıyorsa' diyordu); bütünlüğü boyut doğrulaması ve cihaz testi sağlıyor; (6) `tokio` `fs`, `QuicFileEvents` arayüzü. **Dürüst notlar:** (a) Mac Debug uygulaması yeniden başlatıldıktan sonraki **ilk** QUIC bağlantısı bir kez 5 sn `Timeout` ile düştü, sonraki tüm denemeler çalıştı; neden araştırılmadı, betik oturumu bir kez yeniden deniyor. (b) İlk `fileresume`/`file` koşularında betikteki boşluklu yol hataları ve açık bırakılan oturum düzeltildi; hiçbiri uygulama kodunu etkilemiyordu. (c) 50 MB'lık WS duman testi **çalıştırılmadı** (telefon kullanıcıya gerekti); WS yoluna dokunan tek değişiklik `saveIncomingFile`'dan çıkarılan `recordSavedFile`, `FileInbox`/`FileSink` testleri değişmeden geçiyor. (d) Telefon kullanımdayken arayüze dokunulmadı: servis, hata ayıklama alıcısı üzerinden arayüzsüz başlatıldı. (e) Telefonda `Download/Link to Mac` kullanıcının kendi belgelerini de içeriyor; senaryolar yalnız `pull-<id>.bin` dosyalarına dokunur.)*

### [x] 2.4 Mac alıcı: dizin, yedekleme dışı, id doğrulama, boş alan, resume, bitiş

**Amaç.** Mac'te QUIC ile gelen dosyayı güvenle yazmak; Kaydetme klasörü başka bir diskteyse kopya maliyetini hesaba katmak. *(Yeniden yazıldı, kullanıcı onaylı 2026-11-28: resume Android'deki gibi (madde 3), boş alan payı (madde 4), telefona debug test göndericisi (madde 9) ve oturumun transfer sürerken idle sayılmaması (madde 8) eklendi.)*

**Yapılacaklar.**
1. Yarım dosya dizini: `~/Library/Application Support/LinkToMac/inbox/` (`FileDrop.swift` WS yolu bugün `temporaryDirectory` kullanır; macOS orayı temizleyebilir). Dizine `isExcludedFromBackup = true` (Time Machine'e girmez). Yalnız QUIC yolu yeni dizini kullanır; WS `FileInbox` değişmez.
2. Dosya adı `<id>.qpart`; **Mac bugün temp adlarını bilerek rastgele UUID veriyor** ki güvenilmeyen `id` dosya yolunu yönlendiremesin. `id` dosya adı olacağı için `^[0-9a-f]{8}$` doğrulaması zorunlu, uymayan `bad-id` ile reddedilir.
3. **Resume (`have`), Android 2.3 ile aynı kural.** Aynı `id` için `.qpart` varsa `have = floor(uzunluk / 1 MiB) × 1 MiB` ve dosya o noktaya `truncate` ile kısaltılır (yırtık son blok yeniden yazılır). Uzunluk `size`'tan büyükse `.qpart` atılır, `have = 0`. Hata ya da kopmada `.qpart` **silinmez**. Açılışta **6 saatten** eski `.qpart`'lar silinir; saklama süresinin ayrıntısı ve "yarım dosyalar sessizce silinmez" kuralı 2.6'ya kalır.
4. **Boş alan** (Android'deki 64 MiB payla aynı): yarım dosya diskinde `size − have + 64 MiB`; Kaydetme klasörü (`FileDropStore` klasörü) **başka bir diskteyse** (`volumeIdentifierKey` farklı → yeniden adlandırma kopyaya dönüşür) o diskte ayrıca `size + 64 MiB`. Yetmezse `{"ok":false,"err":"space"}`.
5. Bitiş: veri tam yazılıp `synchronize()` yapıldıktan sonra mevcut `moveIn` (yeniden adlandırma/taşıma) → `{"ok":true}` **yalnız bundan sonra**; `FileDropStore` çakışma kuralları (ad 2, ad 3 …) mevcut yolla. Gelen bayt sayısı `size`'a eşit değilse `size` hatası ve `.qpart` silinir; taşıma başarısızsa `write` ve `.qpart` korunur. `MacNotifier` özet bildirimi ve Files geçmişi WS yolundaki aynı kod parçasından (`recordReceivedFile`).
6. Sınırlar: en fazla 2 eş zamanlı transfer (`too-many`), aynı `id` ikinci kez `busy`; mevcut sanitizer'lar.
7. **Geri basınç:** gövde ≤ 1 MiB'lık okumalarla alınır, bir sonraki okuma yazma bitince istenir (QUIC akış denetimi telefonu doğal olarak yavaşlatır). Disk işleri dinleyici kuyruğunda değil kendi seri kuyruğunda çalışır. FIN, sonuç mesajından sonra ayrı bir boş `.finalMessage` ile verilir (0.6 bulgusu).
8. **Oturum idle sayılmaz:** transfer sürerken (özellikle harici diske uzun taşıma sırasında, bayt akmazken) `QuicServer` zamanlayıcısı `tick`'ten önce `touch` yapar; yoksa 30 sn'lik idle kuralı oturumu keserdi.
9. **Telefona debug test göndericisi (yalnız test için, 2.3'teki Mac `PUSH`'unun aynası).** Gerçek gönderici 2.5'te; ondan önce Mac alıcısını gerçek cihazda denemek için Rust `Client::send_test_file` (bidi stream + desen kaynağıyla `send_file`; desen `(offset*31+7) % 251`), JNI, `QuicManager.debugSendTestFile`, `ClipForegroundService.debugPushFile` ve yalnız `src/debug`'daki alıcıda `QUIC_FILE_PUSH` broadcast'i. Log satırı `quic-file-push: SENT ok <have> <ms>` / `SENT err <code>`. Localhost için `echo_client`'a `file` senaryosu.

**Dosyalar.** `FileDrop.swift` (`currentFolder()`), `Quic/QuicFileReceiver.swift` (saf kurallar), `Quic/QuicFileInbox.swift` (disk), `Quic/QuicListener.swift`, `Quic/QuicService.swift`, `RelayClient.swift`, `mac/Tests/QuicFileReceiverTests.swift`, `mac/Tests/QuicFileInboxTests.swift`, `QuicListenerIntegrationTests.swift`; telefon: `quic-core/src/client.rs`, JNI, `examples/echo_client.rs`, `QuicCore.kt`, `QuicManager.kt`, `QuicSelfTest.kt`, `ClipForegroundService.kt`, `src/debug/.../QuicSelfTestReceiver.kt`, `mobile/scripts/quic-device-test.sh`.

**Testler (beklenen sonuç).** swift-testing (geçici dizin, sahte hacim kimliği ve boş alan): geçersiz `id` (`../x`, büyük harf, 7/9 karakter) reddedilir; üçüncü transfer `too-many`, aynı `id` `busy`; `have` 1 MiB'a **aşağı** yuvarlanır (0, blok−1, blok, blok+1, uzunluk > size); farklı hacimde `size − have + pay` ve `size + pay` gerekir (sınırda −1 bayt ret, tam değer kabul), aynı hacimde yalnız ilki; dizin `isExcludedFromBackup` değerini taşır; bitişte `ok` yalnız taşımadan sonra; uyuşmazlıkta `size` ve `.qpart` silinir; yazılamayan hedefte `write` ve `.qpart` kalır; `purge` yalnız 6 saatten eski `.qpart`'ları siler. Mevcut `FileInboxTests` değişmeden geçer.
Entegrasyon (localhost, `echo_client file`): küçük ve 64 MiB dosya bayt bayt eşit; önceden bırakılmış 3,5 MiB `.qpart` ile `have` = 3 MiB; `space`, `bad-id`, `too-many`. Rust: `PatternReader` ve `send_test_file` ↔ `receive_file` süreç içi testi.
Cihaz: 2 GB dosya Mac'e gelir, Kaydetme klasöründe görünür, SHA-256 eşit; Kaydetme klasörü harici diskte iken de çalışır (oturum düşmez); `kill -9` ile Mac öldürülüp aynı dosya yeniden itilince `have` > 0 ve 1 MiB'ın katı, SHA-256 eşit.

**Bitti ölçütü.** Mac alıcı QUIC dosyasını kalıcı ve yedekleme dışı dizine yazıp doğru bitiriyor; yarım dosyalar yeniden başlatmadan sonra da resume ediliyor; alan iki disk için doğru hesaplanıyor. *(Sonuç, 2026-11-30: **geçti.** **Rust:** tüm testler ve `clippy -D warnings` temiz. **Mac:** 36 QUIC entegrasyon testi geçti (`quic-it.sh`: küçük/boş/64 MiB dosya bayt bayt eşit, 3,5 MiB `.qpart` ile `have` = 3 MiB, kopma sonrası resume, `space`, `bad-id`, `too-many`). **JVM:** 300/300, **bun:** 133/133, lint ve log gizliliği temiz. **Cihaz (Galaxy S24 Ultra, <campus Wi-Fi>, Mac Debug):** `macfile`: 64 MB SHA-256 doğru, `.qpart` kalmadı, inbox yedekleme dışı, 100 TB `space`, geçersiz id `bad-id`; `macfilebig`: 2 GB SHA-256 doğru, 113 sn (18,1 MB/sn); `macfileresume`: `kill -9` ile ~205 MB'ta öldürüldü, `.qpart` korundu, yeniden itmede `have` = 195 MiB, 1 GB SHA-256 doğru; `macfileext`: Kaydetme klasörü başka hacimde (harici SSD), 2 GB SHA-256 doğru, 181 sn (11,3 MB/sn, taşıma kopyası dahil), oturum düşmedi. **Test sırasında bulunan hata:** `PatternReader::poll_read` `self.pos`'u ilerletmiyordu; her okuma desenin başından başlıyordu. Tek okumalık küçük dosyalar geçtiği için ≥ 8 MiB'lık 3 Mac entegrasyon testi (64 MiB, resume, kopma sonrası resume) içerik uyuşmazlığıyla düştü; `clippy`'nin 'gereksiz `mut`' uyarısı aynı hatayı işaret ediyordu. `self.pos += n` eklendi, `.so` yeniden derlendi. **Dürüst notlar:** (a) Telefon ilk denemede Mac'ten farklı ağdaydı (QUIC yalnız LAN'da çalışır), aynı ağa alınınca senaryolar çalıştı; (b) `macfileext` için 'harici disk' olarak repo'nun harici SSD'si kullanıldı, USB hız farkı ölçülmedi; (c) senaryo betiği test dosyalarını kendisi temizliyor.)*

### [x] 2.5 Gönderen taraflar

**Amaç.** Her iki yönde QUIC ile dosya göndermek; mevcut toplu gönderim, ilerleme ve iptal giriş noktalarına bağlanmak. *(Yeniden yazıldı, kullanıcı onaylı 2026-11-30: oturum yaşam döngüsü, Rust fd/ilerleme/iptal, Android ve Mac göndericinin ayrıntıları ve ek testler eklendi: madde 6–10; ayrıntı ve gerekçe 'Açık plan netleştirmeleri' madde 2.)*

**Yapılacaklar.**
1. Transfer `id`: mevcut deterministik formül `SHA-256(name|size|mtime|dir)` ilk 8 hex (değişmez). Aynı dosya tekrar gönderilince resume çalışır.
2. Android gönderen: paylaşım/seçici URI'sinden `openFileDescriptor` ile alınan fd `detachFd()` ile doğrudan Rust'a verilir (JNI üzerinden bayt kopyalanmaz); Rust fd'den okur, `have` kadar atlar (seek), akıtır. Mevcut `SendItem`/`FolderWalker`/`FileHistory` korunur.
3. Mac gönderen: `FileHandle` → QUIC stream; gönderim tamamlanma geri çağrılarıyla geri basınç; mevcut `FileBatchPlanner`/`BatchProgress`/`cancelOutgoing()` korunur. **FIN ayrı gönderilir (0.6 bulgusu, kullanıcı onaylı 2026-11-15):** veri hep `contentContext: .defaultMessage, isComplete: false` ile gider; FIN, son veri parçasından hemen sonra ayrı, boş bir `.finalMessage` gönderimiyle (`content: nil, isComplete: true`) verilir. Veri taşıyan bir `.finalMessage`, uçuşta başka gönderimler varken sonunu karşıya teslim etmedi (son ~1–2 MB eksik kaldı) ve gönderimin tamamlanma bildirimi gelmedi. Aynı anda en çok 4 gönderim uçuştadır (0.6'da ölçülen). Bu kural Mac'in başlattığı her stream için geçerlidir.
4. Alıcıdan `{ok:true}` gelmeden transfer "gönderildi" sayılmaz (dürüst alındı bilgisi); `{ok:false, err}` kullanıcıya anlamlı hata olarak gösterilir.
5. Hız sınırı hazırlığı (0.7 sonucu, kullanıcı onaylı 2026-11-18): Mac → telefon gönderimi, hızı **çalışma sırasında değiştirilebilen** bir token-bucket'tan geçer (spike'taki `TokenBucket`: hız B/sn, 0 = sınırsız, burst 64 KiB, gönderim parçası 64 KiB, `setRate(_:nowNs:)` önce birikmiş jetonları eski hızla işler, sonra yeni hızı uygular). Sınırlıyken uçuştaki veri en çok 1 MiB'dır (`inFlightMax`); sınırsızken 0.6'daki gibi en çok 4 gönderim. Varsayılan sınırsız; hızı Faz 6.1'in `DelayRateController`'ı (`Quic/DelayRateController.swift`, 0.7'de yazılıp test edildi) 100 ms'de bir ayarlar. Sabit bir "%50" hızı yoktur.
6. **Oturum yaşam döngüsü (onaylı).** `file`, Mac `supportedKinds`'e ve Android `autoAcceptKinds`'e girer; gönderen taraf oturum yoksa `q.req {kind:"file"}` ister, `q.offer` ile bağlanılır (açılış için en çok 10 sn); transfer sürerken oturum idle sayılmaz, son transferden 30 sn sonra kendiliğinden kapanır; oturum meşgul ya da açılamıyorsa ≤ 1 GiB dosya WS yoluna düşer, daha büyüğü açık hatayla biter.
7. **Rust çekirdek.** `Command::SendFile{key, header, source}` (fd'den `tokio::fs::File`; `have` kadar atlama: seek edilebiliyorsa `seek`, değilse okuyarak at), `Event::FileProgress{key, done}` (≥ 1 MiB ya da 250 ms) ve `Event::FileSent{key, outcome}`, `Client::cancel_file(key)` (akışı reset eder, alıcı parçayı korur). JNI: `nativeSendFile` (fd `detachFd` ile verilir, Rust kapatır; çağrı başarısızsa Kotlin kapatır), `nativeCancelFile`, `onFileProgress`, `onFileSent`. 2.4'ün debug `send_test_file`'ı aynı görev üzerine oturur.
8. **Android.** `SendItem.openFd` (URI: `openFileDescriptor("r")`; hazırlanmış dosya: `ParcelFileDescriptor.open`; olmayan öğe WS'te kalır); `quic/QuicFileSender.kt` (saf kurallar: id doğrulama, hata → mevcut cümleler, ilerleme baytı → 640 KiB'lık chunk sayısı); `sendAsFile` içinde yol dalı; `MAX_TRANSFER_BYTES` denetimleri (`sendAsFile`, `ShareActivity`, `FolderWalker`) yalnız WS yolunda.
9. **Mac.** `Quic/QuicFileSender.swift` (2.3'teki DEBUG `pushTestFile`/`pushPump`/`readMessage`'ın üretim hâli; kaynak `FileHandle`, 1 MiB blok, ≤ 4 uçuşta, ayrı boş `.finalMessage`); `FileSender.sendOne` başında yol dalı; ilerleme `contentProcessed` toplamı (`ok` gelene kadar `size − 1` ile sınırlı); iptal akışı kapatır; `Quic/TokenBucket.swift` (spike'tan, testli, varsayılan sınırsız); `FileBatchPlanner`'ın 1 GiB reddi kalkar (karar gönderim anında); `.waitForLan`/`.tooLarge` 2.5'te açık hata cümlesiyle biter ("LAN bekleniyor" 2.8'in); `quicFilesServed = true`, `effective` kalkar.
10. **Ek testler.** Rust: süreç içi `send_file` (fd kaynağı: seek'li ve seek'siz) ↔ `receive_file`, iptalde alıcıda parça korunur. Kotlin: `QuicFileSender` kuralları. Swift: `TokenBucket`; `QuicFileSender` ↔ Rust alıcı localhost (`recv` senaryosu): 64 MiB bayt bayt eşit, FIN gelir, tamamlanma alınır. Cihaz (ek): her yönde `kill -9` ile resume; transfer ortasında LAN düşünce açık hatayla biter ve Files geçmişinden devam ettirilebilir (WS'e geçiş 2.7'nin).

**Dosyalar.** `FileTransfer.swift`/`Quic/QuicFileSender.swift`, `ClipForegroundService.kt`/`quic/QuicFileSender.kt`, `quic-core/src/file.rs`.

**Testler (beklenen sonuç).** Birim: `id` formülü iki platformda aynı vektörle; `have` kadar atlama (gönderilen bayt sayısı = `size − have`); `{ok:false}` hata eşlemesi. Cihaz: 200 MB dosya her yönde gider, alıcıda SHA-256 eşit; çok dosyalı bırakma tek toplu ilerleme/özet gösterir; 2.1'e göre eski peer'e WS yolu kullanılır. Mac göndericisi için ayrıca localhost'ta 64 MiB: son bayt teslim edilir, FIN gelir, gönderim tamamlanma bildirimi alınır ve SHA-256 eşit (veri taşıyan `.finalMessage` ile bu test başarısız olurdu). Referans sayılar (0.6, bilgi amaçlı, eşik değil): 1 GiB ilk dakikalarda ~22 MB/sn, 10 GiB'ta telefon ısındıkça ortalama ~14 MB/sn.

**Bitti ölçütü.** İki yönlü QUIC dosya gönderimi mevcut arayüzlerle çalışıyor. *(Sonuç, 2026-11-30: **geçti.** **Rust:** `SendSource` (seek'li `FdSource`, seek'siz okuyarak atlayan `ReadSkip`, `PatternReader`), ilerleme sayan `Progress`, `Client::send_file`/`cancel_file`, `FileProgress`/`FileSent` olayları (her `send_file` tam bir `FileSent` ile biter, `Closed`'dan önce); JNI `nativeSendFile`/`nativeCancelFile`. Testler: Rust 21 lib + 37 istemci (fd'den teslim, seek ve seek'siz resume, kısa kaynak, ret kodu, iptal, kopma, bilinmeyen anahtar), `clippy -D warnings` temiz. **Kotlin:** `QuicFileSender` (saf, `FileOut`/`QuicFileOutEvents`), `QuicManager.ensureFileSession`/`sendFile`/`cancelFile`, `SendItem.openFd`, servis dalı; JVM 300 → 323, bun 134, log-gizliliği temiz. **Mac:** `QuicFileSender` (sahte akış/kaynakla 23 test), `TokenBucket` (8), `FileSender` yol dalı (10), `QuicFileRoute`, `QuicServer.ensureSession`/`startFileSend`, `QuicListener.openFileStream`; gerçek `QuicServer` + gerçek rota ↔ Rust `recv` alıcısı 8 entegrasyon testi (64 MiB bayt bayt, resume, ret, iptal, LAN dışı, cevapsız telefon); Mac toplam 418 test geçti. **Cihaz (Galaxy S24 Ultra ↔ Mac Debug, <campus Wi-Fi>):** `send2phone` ve `send2mac` (200 MB, gerçek göndericiler, SHA-256 doğru, QUIC yolu, `.qpart` kalmadı); `send2macresume` (telefon `kill -9` ile ~214 MB'ta öldürüldü, `.qpart` korundu, yeniden gönderimde `have` = 204 MiB, 1 GB SHA-256 doğru); `send2phoneresume` (telefon ~211 MB'ta öldürüldü, Mac göndericisi takılmadan hata verdi, yeniden gönderimde 201 MiB'tan sürdü, SHA-256 doğru); 2.3/2.4'ün `file` ve `macfile` senaryoları yeni göndericiyle regresyonsuz. **Test sırasında bulunanlar:** (1) quinn bir `SendStream`'i düşürünce akışı **temiz kapatır**, bu yüzden iptalde Mac kısa dosyayı tam sanıp `.qpart`'ı silerdi; iptal açıkça `reset` ile yapılıyor ve test ediyor. (2) Rust `recv` test istemcisi sonucu yazar yazmaz bağlantıyı kapatınca Mac makbuzu okuyamıyordu; gerçek telefon oturumu açık tutar, test istemcisi 1,5 sn bekliyor. (3) Network.framework'ün ayrılmış boş stream'i (`Ignored`) önce gelir; `recv` onu atlıyor. **Plan metnine eklenenler (onaylı, madde 6–10 / 'Açık plan netleştirmeleri' 2):** on-demand `file` oturumu (10 sn bekleme, transfer sürerken idle değil, 30 sn sonra kapanır), `have` atlama seek'li/seek'siz, ilk ilerleme raporu zamandan bağımsız, `FileBatchPlanner` boyut sınırı kalktı. **Dürüst notlar:** (a) çok dosyalı bırakmanın tek toplu ilerleme/özeti ve eski peer'in WS yolu cihazda ayrıca denenmedi; `FileSender` batch mantığı değişmedi ve birim testleri (`FileSenderQuicRouteTests`, 72 vakalı `transport` vektörleri) kapsıyor; (b) hız sınırı (`setRate`) birim testli ama uygulamada bağlı değil (varsayılan sınırsız; Faz 6.1); (c) telefonda ilerleme `ParcelFileDescriptor`'dan okunan bayt sayısıdır, teslim değil (makbuzla bitiyor); (d) Mac'te iptal düğmesi cihazda ayrıca denenmedi (IT'de `aCancelWhile…` ve JVM'de iptal testleri var).)*

### [x] 2.6 Saklama süresi, açılışta tarama, kalıcı dizin

**Amaç.** Yarım dosyaların uygulama yeniden başlayınca da kullanılabilmesi. *(Yeniden yazıldı, kullanıcı onaylı 2026-12-01: kalıcı dizin, 6 saatlik süre ve yeniden başlatma sonrası resume 2.3/2.4'te yapıldı ve cihazda denendi (bkz. 'Açık plan netleştirmeleri' madde 3); burada kalan iş kalıp doğrulamalı tarama + liste, testler ve 3 GB cihaz testidir. Yarım dosyaları Files'ta gösterme ve temizletme 2.9 madde 5'e taşındı.)* Bugün iki alıcı da yarım dosya dizinini **bellekte** tutuyor ve açılışta 1 saatten eski temp dosyalarını siliyor (`FileInbox.kt` `init`, Mac `FileInbox` açılışı); yeniden başlayan süreç yarım dosyayı tanımaz (TECHNICAL.md §5.4).

**Yapılacaklar (daraltılmış).**
1. **Mac `scan()`** (`QuicFileInbox.purge` yerine; açılışta `QuicService.init` çağırır): `<dizin>` içinde yalnız `^[0-9a-f]{8}\.qpart$` kalıbına uyan dosyalar tanınır (`QuicFileStream.isId(ad)`); kalıba uymayan hiçbir dosyaya **dokunulmaz** (ne silinir ne listelenir). Tanınanlardan son yazması (`mtime`) 6 saatten eski ve etkin olmayanlar silinir; kalanlar `[Partial{id, size = dosya uzunluğu, lastWrite = mtime}]` olarak döner (etkin transferler listede yoktur). Silinen ve kalan sayısı `quicLog` kuralına uyan sabit cümleyle yazılır (sayı yok, yalnız "scan done").
2. **Android `QuicFileReceiver.partials()`** (liste, aynı biçim): `PendingJournal.all()` kayıtları; `id` = kayıt anahtarı (`^[0-9a-f]{8}$` değilse kayıt düşer), `size` = `statSize` (SIZE sütununa güvenilmez), `lastWrite` = kayıt alanı; her kayıt için satır doğrulanır (var, `IS_PENDING=1`, sahibi bizim paket), doğrulanamayan kayıt düşer, süresi dolan satır ve kayıt silinir (mevcut `sweep` kuralı, değişmedi).
3. **Yarım dosyalar sessizce silinmez:** yalnız 6 saatlik süre dolunca silinir ve silinen sayısı sabit-kelime log satırıyla yazılır (Android'de sayı serbest: mevcut `the janitor removed N`). Kullanıcıya görünür liste ve elle temizleme 2.9 madde 5'te.
4. Değişmeyenler (2.3/2.4'te yapıldı, testleri var): QUIC `have` = `floor(uzunluk / 1 MiB) × 1 MiB`, Mac dosyayı o noktaya `truncate` eder, Android kısaltmaz; WS yarım dosyası bugünkü kuralla (Mac 10 dk bellek + açılışta 1 saatlik temp temizliği, Android aynı) kalır; 640 KiB yuvarlaması ve tek `PartialStore` 2.7'nin işidir (transfer başına süre alanı da orada anlam kazanır).

**Dosyalar.** `Quic/QuicFileInbox.swift` (`scan`), `Quic/QuicService.swift`, `mac/Tests/QuicFileInboxTests.swift`; `quic/QuicFileReceiver.kt` (`partials`), `quic/PendingJournal.kt`, `QuicFileReceiverTest.kt`; `mobile/scripts/quic-device-test.sh` (`KILL_MODE`).

**Testler (beklenen sonuç).** Birim (geçici dizin, enjekte saat): yeni `QuicFileInbox`/`QuicFileReceiver` örneği (süreç yeniden başlangıcı simülasyonu) yarım dosyayı listeler ve `offer` aynı `id` için `have`'i doğru döndürür; 6 saatten eski dosya silinir, tam eşikte (6 saat) ve altında kalır; kalıba uymayan ad (`notes.qpart`, 7/9 karakter, büyük harf, `<id>.part`, uzantısız) ne silinir ne listelenir, eski olsa bile; etkin transfer ne silinir ne listelenir; Android'de satırı olmayan / `IS_PENDING=0` / başkasına ait kayıt listeden düşer. Mevcut `QuicFileInboxTests` ve `QuicFileReceiverTest` değişmeden geçer.
Cihaz: 3 GB transferin ortasında uygulamayı öldür (Android: `kill -9`, ve `am kill` denemesi: yalnız arka plandaki süreci öldürür, ön plan servisi olan süreç yaşarsa bu dürüstçe yazılır; Mac: `kill -9`), yeniden aç, aynı dosyayı gönder → kaldığı yerden sürer, SHA-256 eşit (`send2macresume` ve `send2phoneresume`, `RESUME_MB=3072`).

**Bitti ölçütü.** Yeniden başlatmadan sonra QUIC yarım dosyası 6 saat boyunca devam ettirilebiliyor. *(Sonuç, 2026-12-01: **geçti.** **Mac:** `QuicFileInbox.scan()` `purge`'ün yerini aldı (`QuicService.init` açılışta çağırır): yalnız `<id>.qpart` (`^[0-9a-f]{8}$`) tanınır, kalıba uymayan hiçbir ad (`notes.qpart`, 7/9 karakter, büyük harf, `.part`, `.bak`, `a.b.qpart`…) ne silinir ne listelenir; mtime'ı 6 saatten eski olan silinir (tam 6 saat kalır), etkin transfer ne silinir ne listelenir; kalanlar `Partial{id, size, lastWrite}` olarak yeni → eski döner. Yeniden başlatma testi: yeni `QuicFileInbox` aynı klasörde yarım dosyayı bulur ve aynı `id` için `have`'i 1 MiB'a aşağı yuvarlayıp dosyayı keser. Log: yalnız sabit cümle (`expired partial files removed`), sayı ve ad yok. **Android:** `QuicFileReceiver.partials()` (`PendingJournal` + satır doğrulaması: `IS_PENDING=1`, bizim, uzunluk descriptor'dan; süresi dolan, çalışan ve satırı olmayan düşer; hiçbir şey silmez/loglamaz); `sweep` değişmedi ve listeyle uyumlu. **Testler:** Mac 422 (QuicFileInboxTests 11 yeni/dönüştürülmüş scan testi), JVM 323 → 331 (8 yeni), log gizliliği temiz. **Cihaz (Galaxy S24 Ultra ↔ Mac Debug):** `macfileresume` 3 GB: Mac `kill -9` ile ~201 MB'ta öldürüldü, yeniden açıldı, aynı dosya yeniden itildi, `have` = 191 MiB, SHA-256 doğru, `.qpart` kalmadı; `send2phoneresume` 3 GB: `am kill` ön plan servisli süreci **öldürmedi** (beklenen: servis 'güvenle öldürülebilir' sayılmaz), script bunu yazıp SIGKILL'e düştü; ~262 MB'ta öldürüldü, Mac göndericisi takılmadan hata verdi, yeniden gönderimde 250 MiB'tan sürdü, SHA-256 doğru. **Plan metnine eklenenler (onaylı):** madde 1–4 daraltıldı, yarım dosyaları gösterme/temizleme ve Mac `<id>.json` yan dosyası 2.9 madde 5'e taşındı. **Dürüst notlar:** (a) kalıcı dizin, 6 saatlik süre ve yeniden başlatma sonrası resume 2.3/2.4'te yapılmıştı, burada yeniden yazılmadı; (b) transfer başına süre alanı ve 640 KiB yuvarlaması tek `PartialStore` ile 2.7'de; (c) `partials()` Android'de henüz hiçbir yere bağlı değil (liste 2.9'un UI'si için hazır); (d) `am kill` ile gerçek One UI temizleyicisi aynı şey değildir: o ön plan servisini de öldürebilir, bu cihazda ölçülmedi.)*

### [x] 2.7 Çapraz resume (WS ↔ QUIC)

**Amaç.** Aynı dosyanın bir bölümü bir yoldan, kalanı diğerinden gelebilsin (link relay'e düşünce ya da LAN'a dönünce). *(Yeniden yazıldı, kullanıcı onaylı 2026-12-02: göndericinin otomatik düşüşü eklendi (madde 5), WS → QUIC yönünde yarıda yükseltme kapsam dışı; bkz. 'Açık plan netleştirmeleri' madde 4.)* *(Android tarafı yeniden yazıldı, kullanıcı onaylı 2026-11-19, 0.10 sonucu: QUIC'e değen yarım dosya artık `.qpart` değil, 2.3'teki MediaStore bekleyen girdisidir.)*

**Yapılacaklar.**
1. **Formüller (saf, iki platformda aynı, vektörle sabit; `quic-control.json` yeni `cross_resume` bölümü).** WS → QUIC: `have_bytes = have_chunks × 640 KiB`. QUIC → WS: önce QUIC'in kendi kuralı (`have = floor(uzunluk / 1 MiB) × 1 MiB`, 2.3/2.4), sonra `have_chunks = floor(have / 640 KiB)`; yarım kalan son chunk yeniden gelir. Sınır değerleri: 0, tam chunk, chunk−1, chunk+1, tam MiB, MiB±1, 1 GiB. Kotlin ve Swift'te `CrossResume` (saf), ikisi de aynı vektörü çalıştırır.
2. **Alıcı, Mac.** WS `FileInbox`'ın yarım dosyası bellekte `seen`/`contiguous` kümeleriyle tutulur; temp dosyası rastgele UUID adlıdır. (a) **QUIC → WS:** bir `id` için ilk WS chunk'ı geldiğinde kalıcı dizinde `<id>.qpart` varsa (ve QUIC tarafında etkin değilse) WS onu açar, chunk'ları `seq × 640 KiB` konumuna yazar, `seen`/`contiguous` kümelerini madde 1'in `have_chunks` değerinden kurar (dosya o chunk sınırına `truncate` edilir); tamamlanınca `.file(<id>.qpart>)` olarak mevcut `moveIn` yoluna girer. **QUIC'e değmiş yarım dosya WS'te süre dolumu ya da çıkarma ile silinmez** (yalnız tutamak kapanır; 6 saatlik kural QUIC'in tarama/süresidir). (b) **WS → QUIC:** QUIC `offer`'ı bu `id` için `<id>.qpart` bulamazsa WS'in yarım dosyasını **devralır** (`RelayClient` üzerinden `FileInbox.release(id)`, MainActor'a kısa bir `sync` sıçraması): temp dosya `<id>.qpart` olarak yeniden adlandırılır (hacim farklıysa kopya), bayt sayısı `have_chunks × 640 KiB`'a kısaltılır, ardından QUIC'in mevcut kuralı (1 MiB'a aşağı + `truncate`) uygulanır.
3. **Alıcı, Android.** (a) **QUIC → WS:** WS `FileInbox`, `id` için geçerli bir QUIC yarım dosyası varsa (`PendingJournal` kaydı + bekleyen satır doğrulaması, çalışmıyor, 6 saati aşmamış) chunk'ları bekleyen satırın `"rw"` fd'siyle `seq × 640 KiB` konumuna yazar (kısaltma yok: fazlalık yeniden gelen chunk'larla ezilir, dosya `size`'ı aşamaz), `seen`/`contiguous` madde 1'den kurulur. Tamamlanınca **kopyalanmaz**: `IS_PENDING=0` yapılır, kayıt silinir, Files geçmişi ve bildirim WS yolundaki aynı parçadan geçer. QUIC'e değmiş yarım dosya WS süre dolumuyla silinmez. (b) **WS → QUIC:** `QuicFileReceiver.offer`, kayıt defterinde `id` yoksa WS'in yarım dosyasını (`cacheDir/in-<id>`) devralır: yeni bekleyen satır açılır, ardışık önek (`have_chunks × 640 KiB`, en çok 1 GiB) satıra kopyalanır, kayıt yazılır, `.part` silinir; `have` mevcut kuralla 1 MiB'a aşağı yuvarlanır.
4. WS-only yarım dosyaların kuralı değişmez (10 dk bellek, açılışta 1 saatlik temp temizliği). Yalnız 1 GiB altı dosyalar WS'e düşebilir; üstü 2.8'in işidir.
5. **Göndericinin otomatik düşüşü (onaylı eklenti).** QUIC bir dosyanın ortasında koparsa (akış ya da bağlantı koptu) ve `FileTransportChoice` yeniden sorulduğunda `.ws` diyorsa (≤ 1 GiB, link relay'e geçti), gönderici **aynı dosyayı WS ile `have`'ten** sürdürür: kullanıcıya hata, "Lost the connection" ve yeniden dene gerekmez. Link durumunun oturması için seçim en çok 20 sn, 0,5 sn aralıkla yeniden sorulur; hâlâ `.quic` ise QUIC bir kez daha denenir, o da kopunca bugünkü hata (fatal) kalır. `.waitForLan` / `.tooLarge` bu aşamada bugünkü açık cümleyle biter (2.8). Mac: `FileSender.sendOne` (yeni `QuicRouteResult.linkLost`), Android: `ClipForegroundService.sendAsFile` (yeni `QuicSend.LinkLost`). **WS → QUIC yönünde yarıda yükseltme yoktur:** WS ile başlayan dosya WS ile biter; LAN dönünce aynı dosya yeniden gönderilirse QUIC kaldığı yerden sürer.

**Dosyalar.** `Quic/CrossResume.swift`, `quic/CrossResume.kt`, `protocol-vectors/quic-control.json` (`cross_resume`), `FileDrop.swift` (`FileInbox`), `Quic/QuicFileInbox.swift`, `RelayClient.swift`, `FileTransfer.swift`, `Quic/QuicFileRoute.swift`; `FileInbox.kt`, `quic/QuicFileReceiver.kt`, `ClipForegroundService.kt`, `quic/QuicFileSender.kt`.

**Testler (beklenen sonuç).** Vektör: iki formül, sınır değerleri iki platformda aynı. Birim (Mac): WS-only temp dosya QUIC `offer`'ında `<id>.qpart`'a devredilir, önek bayt bayt eşit, `have` doğru, WS temp artık yok; `<id>.qpart` WS chunk'ıyla devam eder (`seen`/`contiguous` doğru, kısaltma doğru, tamamlanınca `moveIn`), QUIC'e değmiş yarım dosya WS `sweep`/`discard`'ında silinmez; QUIC'te etkin olan `id` için WS reddedilir. Birim (Android): WS-only `.part` bekleyen satıra kopyalanır (önek eşit, `.part` silinir); QUIC yarım dosyası WS chunk'ıyla devam eder, fazlalık ezilir, **kısaltma çağrılmaz**, tamamlanınca `IS_PENDING=0` ve kopya yok; geçersiz/süresi dolmuş/başkasına ait kayıtta WS kendi dosyasına düşer. Birim (gönderici): `FileSender` QUIC `linkLost` sonrası `choose` `.ws` derse aynı dosyayı WS ile sürdürür, `.quic` kalırsa bir kez QUIC dener, sonra fatal; Android aynı. Cihaz: 500 MB dosya QUIC ile başlar, telefon Wi-Fi → mobil veri, dosya relay'den **kendiliğinden** biter, SHA-256 eşit (iki yönde); tersi: relay'de WS ile başlayan dosya kesilir, LAN dönünce aynı dosya yeniden gönderilir, QUIC kaldığı yerden sürer, SHA-256 eşit.

**Bitti ölçütü.** Link değişiminde 1 GiB altı dosya iki taşıma arasında bozulmadan devam ediyor. *(Sonuç, 2026-12-02: **geçti.** **Vektör:** `cross_resume` bölümü (23 vaka, bağımsız bir oracle'dan: WS → QUIC `chunk × 640 KiB` sonra 1 MiB'a aşağı; QUIC → WS önce 1 MiB'a aşağı sonra `floor(/640 KiB)`; sınırlar 0, tam chunk, ±1, MiB±1, 1 GiB) ve `ws_chunk_bytes` / `quic_block_bytes` sabitleri; Swift ve Kotlin `CrossResume` aynı dosyayı çalıştırır. **Mac:** WS `FileInbox` QUIC `.qpart`'ı `openBacked` ile açar (`seen`/`contiguous` formülden, son chunk hiç sayılmaz, `backedByQuic`: süre dolumu/çıkarma dosyayı silmez), `QuicFileInbox` WS yarım dosyasını devralır (`adopt`: yeniden adlandır, `CrossResume.bytes`'a kısalt; WS 3 sn'den yeni yazıyorsa `busy`; var olan `.qpart` kazanır), `RelayClient.connectQuicInbox` ikisini bağlar. **Android:** `WsBridge`/`WsPartialSource`/`PendingWriter`; WS `FileInbox` QUIC yarım dosyasının bekleyen satırında biter (`DoneInPlace`, `IS_PENDING=0`, kopya yok, kısaltma yok), `QuicFileReceiver.offer` WS önekini yeni satıra kopyalar (`adoptWs`), WS devam ederken `busy`, janitor ve `partials()` atlar. **Gönderici düşüşü:** Mac `QuicRouteResult.linkLost` + `FileSender.settleAfterBreak`, Android `QuicSend.LinkLost` + `QuicFallback.settle` (0,5 sn aralıkla en çok 20 sn yeniden sor; `.ws` → aynı dosya WS'te `have`'ten, hâlâ `.quic` → bir kez daha QUIC, sonra hata). **Testler:** Mac 444 (yeni: `CrossResumeTests` 4, `CrossPathInboxTests` 10, `FileSenderQuicRouteTests` +6 düşüş, `FileTransportChoiceTests` +2), QUIC entegrasyon 44, JVM 323 → 352 (`QuicFileReceiverTest` +10 çapraz yol, `QuicFallbackTest` 7, `CrossResumeVectorTest` 4), bun 137, lint ve log gizliliği temiz, Release kapısı yeşil. **Cihaz (Galaxy S24 Ultra ↔ Mac Debug, <campus Wi-Fi> + hücresel veri):** `cross2phone` (80 MB): QUIC ile başladı, ~8 MB'ta Wi-Fi kesildi, Mac göndericisi aynı dosyayı relay'den, QUIC yarım dosyasında devam ederek kendiliğinden bitirdi, SHA-256 doğru; `cross2mac` (80 MB): ~9 MB'ta kesildi, telefon aynı dosyayı WS'e taşıdı, Mac `.qpart`'ta tamamladı, kopyasız, `.qpart` kalmadı, SHA-256 doğru; `crossback2phone` (60 MB): relay'de WS ile başladı, 20 MB'ta hücresel veri de kesildi, Mac göndericisi bıraktı, Wi-Fi gelince aynı dosya QUIC ile **WS yarım dosyasını devralıp** 19 MiB'tan sürdü, SHA-256 doğru; `crossback2mac` (60 MB): ~3 MB'ta kesildi, QUIC 3 MiB'tan sürdü, SHA-256 doğru. **Test sırasında bulunanlar:** (1) **Mac'te bayat LAN soketi:** Wi-Fi kapanınca telefon relay'e geçer ama Mac'in LAN soketi yaklaşık bir dakika bağlı görünür; `choose` `.quic` demeye devam edip düşüş 20 + 10 sn sonra 'bağlantı koptu' ile bitiyordu. Telefon tek link tutar (LAN katılınca relay durur), bu yüzden relay'de telefon varsa LAN'dan çıkmıştır: `FileTransportChoice.link(lanConnected:relayOnline:)` ve `RelayClient.lanIsActive` (dosya yönlendirmesi ve QUIC oturumu bununla); çakışmada relay seçmek zararsız, bayat LAN'a göndermek zararlı. (2) Mac yeniden başlayınca **ilk QUIC bağlantısı yine 5 sn Timeout** ile düştü (2.3'ten bilinen not, neden bulunamadı) ve dosya sessizce WS'ten gitti; senaryolar bu yüzden 1 MB'lık bir ısınma dosyası gönderiyor. (3) İlk testlerde Wi-Fi'ı kesmeden dosya bitiyordu (LAN ~18 MB/sn): eşik küçültüldü, yoklama sıklaştırıldı, `have` üst sınırı kesintiden sonraki gerçek yarım dosya boyutundan alınıyor. **Plan metnine eklenenler (onaylı):** madde 5 (göndericinin otomatik düşüşü), WS → QUIC yarıda yükseltme yok. **Dürüst notlar:** (a) hücresel veri kullanıldı (toplam yaklaşık 170 MB; plan 500 MB demişti); (b) hücresel yükleme hızı çok değişkendi (bir denemede 120 sn'de 0,6 MB), `crossback2mac` iki denemede şebeke yüzünden eşiğe varamadı, üçüncüde geçti; (c) `crossback2phone`'un yeni (kesintiden sonraki boyuttan) üst sınır denetimi yeniden koşturulmadı, eski denetimle geçmişti; (d) 1 GiB üstü dosya relay'de hâlâ açık cümleyle biter ('LAN bekleniyor' 2.8); (e) Mac'te WS ile biten QUIC yarım dosyası süreç yeniden başlatıldıktan sonra bellekteki `seen` kümesi olmadığı için yine `.qpart` olarak QUIC'in 6 saatlik kuralında kalır, yeniden başlatma sonrası WS devamı cihazda ayrıca denenmedi.)*

### [x] 2.8 Link değişimi: "LAN bekleniyor"

**Amaç.** 1 GiB'tan büyük dosyanın relay'e düşünce nasıl davranacağını netleştirmek (WS sınırı yüzünden devam edemez).

**Yapılacaklar.**
1. LAN'da süren transfer sırasında link relay'e geçerse: 1 GiB'a kadar dosya WS'den devam eder (2.7); daha büyüğü "LAN bekleniyor" durumunda **duraklar** (hata değil).
2. Files ekranı bu durumu gösterir (uygulama dili İngilizce: örn. "Waiting for local network") ve **otomatik** yeniden dener: LAN-direct link geri gelince aynı dosya aynı `id` ile gönderilir, `have` ile kaldığı yerden sürer.
3. Mevcut `Interrupted` davranışı (öldürülmüş süreçteki `active` satır) korunur; "LAN bekleniyor" yeni bir durum olarak `FileHistory`'de saklanır.
4. Mac tarafı gönderici için aynı mantık (`FileSender` durumu + sürükle-bırak toplu ilerleme etiketi).

*(Netleştirmeler, kullanıcı onaylı 2026-12-22.)*
- **Geçiş anı.** LAN düşüp relay henüz bağlanmamışken karşı tarafın `caps` bilgisi silinir ve `choose` `tooLarge` der. `choose` ve vektörler değişmedi; üstüne `PeerCaps.lastSpokeQuic` + `FileTransportChoice.orWait` eklendi: son bilinen `q1` ise `tooLarge` → `waitForLan`.
- **Kuyruk.** Bekleyen dosya batch'ten ayrılır, sıradaki dosyalar devam eder. Devam tetiği "LAN geldi" değil, kuralın `quic` demesidir (LAN-direct **ve** `q1`); dosya tek seferde alınır, iki olay iki gönderim başlatmaz.
- **Vazgeçme.** Satırdan "Stop waiting"; Clear ve satır sınırı bekleyenleri silmez; eşleşme değişince bekleyenler bırakılır. İki taraflı iptal 2.9'da.
- **Kalıcılık.** Telefonda bekleyen satır `source`'u varsa yeniden başlatmayı atlatır, yoksa `Interrupted` olur. Mac geçmişi bellekte olduğu için bekleyen dosya uygulama kapanınca düşer.
- **Paylaşım menüsü** (`ShareActivity`) 1 GiB üstünü hâlâ reddeder; bu aşamada değiştirilmedi. Büyük dosya telefonda dosya seçiciden gönderilir.

**Dosyalar.** `FileHistory.kt`, `files.tsx`/`use-file-history.ts`, `ConnectionManager.kt` (link olayı), Mac `FileSender`/`BatchProgress`, ilgili testler.

**Testler (beklenen sonuç).** Durum makinesi birim testi (sahte link olayları): `active → waitForLan → active/resumed`; 1 GiB altı `waitForLan`'a girmez; otomatik yeniden deneme yalnız LAN dönünce olur. Cihaz: 3 GB QUIC transferi sırasında telefon Wi-Fi → mobil veri: Files "bekleniyor" gösterir; Wi-Fi dönünce kendiliğinden devam eder, hash eşit.

**Bitti ölçütü.** Büyük dosya relay'de hata vermeden bekliyor ve LAN'a dönünce sürüyor. *(Sonuç, 2026-12-22: **geçti.** **Paketler:** Mac birim 404, QUIC entegrasyon 44, JVM 363, bun 138; lint, `tsc` ve log gizliliği temiz. **Cihaz (Galaxy S24 Ultra ↔ Mac Debug; `quic-device-test.sh` yeni `wait2mac` / `wait2phone`):** telefon → Mac 1,1 GB: Wi-Fi kesilince bekledi, beklerken veri gelmedi, kendiliğinden 191 MiB'tan sürdü, relay denenmedi, SHA-256 eşit. Mac → telefon 3 GB: aynı, 197 MiB'tan sürdü, SHA-256 eşit. Telefon → Mac 3 GB: bekleme, geçmiş satırı ve kendiliğinden devam betikte geçti; Mac'in Wi-Fi'ı kısa süre başka ağa geçince dosya ikinci kez bekleyip yine kendiliğinden 713 MiB'tan sürdü. Ağ o sırada yavaştı; betik, sabit 600 sn'lik teslim sınırı yetmeyeceği için aktarım sürerken elle durduruldu, teslim ve SHA-256 eşitliği ayrıca doğrulandı (sınır artık dosya boyutuna göre). Regresyon `cross2mac` ve `cross2phone` (100 MB) geçti. Files ekranının bekleme hâli ekran görüntüsüyle görüldü. **Cihazda denenmeyen:** "Stop waiting", servis yeniden başlarken bekleyen satır ve Mac'teki bekleme arayüzü; ilk ikisinin kuralları birim testlerinde. **Bulgu (2.8'den önce de vardı, düzeltilmedi):** `lan error` satırı, istisna metni yüzünden Mac'in yerel adresini telefon loguna yazıyor.)*

### [x] 2.9 İptal, eş zamanlılık, bildirim/ilerleme, geçmiş uyumu

**Amaç.** Kullanıcıya görünen davranışı QUIC yolunda da aynı tutmak.

**Yapılacaklar.**
1. İptal QUIC yolunda iki taraflı: `RESET_STREAM` / `STOP_SENDING`. `caps` ile kapılandığı için eski peer bozulmaz; WS yolundaki tek taraflı iptal aynen kalır. İptalde alıcı yarım dosyayı süresi boyunca korur (resume mümkün).
2. Eş zamanlı transfer: alıcı başına en fazla 2 (mevcut); aşan `too-many`.
3. Bildirim ve ilerleme: mevcut toplu bildirim mantığı (tek güncellenen bildirim, 30 sn sessizlikte yeni küme); RN'e saniyede en fazla 4 ilerleme olayı (`PROGRESS_THROTTLE_MS` kuralıyla uyumlu).
4. Files geçmişi: QUIC satırları mevcut durumları kullanır (`queued/active/done/failed/cancelled` + 2.8'in yeni durumu); "gönderildi" yalnız `{"ok":true}` ile.

5. **Yarım dosyaları göster ve temizlet (2.6'dan taşındı, kullanıcı onaylı 2026-12-01).** Mac: kabul anında `<id>.json` yan dosyası (özgün ad, `dir`, toplam boyut, `mtime`; aynı kalıp ve süre kuralı; `<id>.qpart` ile birlikte silinir), Files sayfasında "Incomplete" satırları (ad, `bayt / toplam`) ve her satır için Clear; `scan()`'in döndürdüğü liste kaynaktır. Android: `PendingJournal.all()`'dan (ad ve boyut zaten kayıtlı) JS'e liste ve temizleme çağrısı (temizleme = bekleyen satırın ve kaydın silinmesi), Files ekranında satırlar. Süre dolunca silme kuralı değişmez.

*(Netleştirmeler, kullanıcı onaylı 2026-12-22.)*
- **Alan tarafta da Cancel düğmesi** vardır (telefonda "Receiving from your Mac" bildirimi, Mac'te alma kartı), yalnız QUIC ile gelen dosyada.
- **Alan taraf iptal edince gönderenin bütün partisi durur**; satırlar "Cancelled" olur, hata bildirimi çıkmaz.
- **Telde yeni kod: `{"ok":false,"err":"cancelled"}`** (JNI numarası 8). Yalnız `STOP_SENDING` "bağlantı koptu"dan ayırt edilemez ve 2.7'nin yeniden göndermesini tetiklerdi. Önce cevap yazılır, akış yaklaşık 1 sn sonra durdurulur. Bunun için iki gönderici cevabı gövde akarken de dinler; son bayttan sonra gelen iptal yok sayılır.

**Dosyalar.** `ClipForegroundService.kt`, `FileHistory.kt`, `RelayClient.swift` (bildirim/ilerleme yolu), `Quic/QuicFileSender.swift`.

**Testler (beklenen sonuç).** Birim: iptal sonrası yarım dosya korunur ve aynı `id` ile devam eder; ilerleme olayı hız sınırı (1 sn'de ≤ 4); üçüncü eş zamanlı transfer reddedilir. Cihaz: iptal iki yönde de karşı tarafı temiz bırakır (stream kapanır, bildirim kalkar); 50 dosyalık klasör tek bildirim ve tek özetle biter.

**Bitti ölçütü.** Kullanıcı arayüzü ve bildirimler WS yoluyla birebir aynı hissettiriyor. *(Sonuç, 2026-12-22: **geçti.** **Paketler:** Mac 465 (QUIC entegrasyon dahil), `quic-it.sh` 50, JVM 380, bun 140, Rust `cargo test` ve `clippy` temiz; lint, `tsc`, log gizliliği temiz; yeni debug komutları Release derlemesinde yok. `file_stream` vektörleri 143. **Cihaz (Galaxy S24 Ultra ↔ Mac Debug, 150–200 MB):** `cancel2mac`, `cancel2phone`, `reject2mac`, `reject2phone`: aktarım durur, parça kalır, kendiliğinden yeniden gönderilmez, elle gönderince kaldığı yerden sürer, SHA-256 eşit; `folder2mac`, `folder2phone`: 50 dosya, tek parti, tek bildirim. Telefondaki Cancel düğmesine, "Incomplete" satırının Remove'una ve 2.8'den kalan "Stop waiting"e gerçekten dokunuldu; Mac'in alma, Incomplete ve bekleme görünümleri uygulamanın kendi çizdiği görüntüyle görüldü. Regresyon: `send2mac`, `send2phone`, `cross2mac`, `cross2phone`, `wait2phone` (1,1 GB) geçti. Mac kapalıyken telefonun ham logunda Mac'in adresi ve relay adı yok. **Cihazda bulunup düzeltilen iki hata:** (1) Mac gönderirken iptal edince telefon "Couldn't save file" diyordu: `NWConnection.cancel()` akışı FIN ile bitiriyor; `streamApplicationErrorCode` ile artık sıfırlıyor. (2) 50 dosya geldiği hâlde bildirim "16 files"de kalıyordu; bildirim güncellemeleri artık saniyede bire indirilip sonuncusu her zaman gösteriliyor (Android'in fazla güncellemeyi düşürdüğü logla değil, düzeltmenin sonucu değiştirmesiyle anlaşıldı). **Koddan bulunup düzeltilen:** dosyanın ortasında gelen ret (ör. dolu disk) kopma sanılıp dosya yeniden gönderiliyordu. **Cihazda denenmeyen:** Mac'teki Cancel ve Clear düğmelerine fareyle basmak (aynı işlevler debug komutuyla çağrıldı) ve servis yeniden başlarken bekleyen satır.)*

### [x] 2.10 Dokümantasyon güncellemesi (Faz 2)

**Yapılacaklar.** `mobile/CLAUDE.md` (FileInbox/PartialStore, `noBackupFilesDir`, QUIC alıcı/gönderen dosyaları), `mac/CLAUDE.md` (`Quic/QuicFile*`, yarım dosya dizini, `isExcludedFromBackup`), kök `CLAUDE.md` ("files" invariant'ına QUIC yolu), `TECHNICAL.md` §5.4 (QUIC dosya yolu, saklama kuralları), `protocol-vectors/README.md`. Dokümanlardaki "1 GiB" ve "10 dk" ifadeleri QUIC istisnasıyla netleştirilir.

**Testler (beklenen sonuç).** Atıf yapılan dosya/satır adları gerçek (grep); eski ve yeni kural birbirini çelişmiyor.

**Bitti ölçütü.** Dokümanlar kodla uyumlu. *(Sonuç, 2026-12-22: **geçti.** `TECHNICAL.md` §5.4'e iki yolun karşılaştırma tablosu (boyut, parça, resume birimi, saklama süresi ve yeri, "Incomplete", iptal) kondu; "1 GiB" ve "10 dk" geçen yerler WebSocket yoluyla sınırlandı (§5.4, güvenlik, arıza tablosu, kapsam). §5.6'nın eskimiş durum notu ("hiçbir dosya QUIC'ten gitmiyor") yeniden yazıldı, dosya ağacına QUIC dosya parçaları eklendi. Kök `CLAUDE.md`'nin dosya kuralına QUIC yolu girdi; `mac/` ve `mobile/` kılavuzlarındaki eskimiş ifadeler (`purge`, "listenin tüketicisi yok", otomatik kabul edilen türler) düzeltildi. `protocol-vectors/README.md`: vaka sayıları dosyadan sayılarak düzeltildi, `cross_resume` satırı ve iki sabit eklendi. **Test:** beş dokümanda adı geçen dosyalar ve QUIC/dosya satırlarındaki tanımlayıcılar betikle kodda arandı, göreli bağlantılar denetlendi; süre ve sınır değerleri (6 saat, 10 dk, 64 MiB, 1 GiB, en çok 2) iki dilin sabitleriyle karşılaştırıldı. Plan metnindeki `PartialStore` kodda yok (2.7'de yerini `WsBridge` ve kayıt defteri aldı), bu yüzden dokümana yazılmadı. `README.md` ve `RoadMap.md`'deki "1 GB" bilerek değişmedi: yayındaki sürümü anlatıyorlar ve QUIC henüz bir sürümde değil; sürüm çıkarken güncellenmeli.)*

### [x] 2.11 Faz 2 genel testi

**Beklenen sonuç.** Tüm bileşen testleri geçer ve şu senaryolar birlikte doğrulanır: (1) LAN'da **10 GB** dosya iki yönde de gider, Files geçmişinde normal görünür, SHA-256 eşit, iki tarafta bellek sabit; (2) transfer sırasında Wi-Fi kesilip geri gelince aynı dosyayı yeniden göndermek kaldığı yerden sürer; (3) **3 GB** transfer sırasında Mac 30 dk uyuyup uyanınca sürer; (4) alıcı uygulama (Android One UI öldürme benzetimi, Mac yeniden başlatma) yeniden başlayınca QUIC yarım dosyası devam eder; (5) relay'deyken 1 GiB sınırı ve mevcut davranış değişmez, 1 GiB üstü "bekleniyor"; (6) disk dolu/yetersiz alan durumları (Android 2× kuralı, Mac farklı hacim) doğru reddedilir; (7) geçersiz `id` reddedilir; (8) yarım dosyalar yedekleme dışı dizinde; (9) mevcut dosya/pano/bildirim özellikleri regresyonsuz.

*(Ara sonuç, 2026-12-22: **aşama açık.** **Geçen (Galaxy S24 Ultra ↔ Mac Debug):** (2) `crossback2mac` 19 MiB'tan, `crossback2phone` yalnız relay kopmayı fark ettikten sonra (düzeltildi, aşağıya bak); (4) `fileresume` ve `macfileresume`, 400 MB, 192 MiB'tan; (5) `relaylimit`: 20 MB iki yönde WebSocket ile, 1,1 GB iki yönde baştan bekledi, relay'den hiç bayt geçmedi, LAN gelince kendiliğinden gitti; (6) `space` reddi iki yönde, `filebig` (500 MB) boş alan 478 MB düştü, `macfileext` (1 GB) başka hacme; (7) `bad-id` iki yönde; (8) Time Machine dışında, telefonda `no_backup`; (9) `regress`. (1)'in küçük provası (`MEM=1`): 1 GB telefon → Mac ve 500 MB Mac → telefon, SHA-256 eşit, geçmişte tek bitmiş satır, bellek sabit (Mac en çok 78 / 85 MB, telefon 165 / 168 MB). Bileşen paketleri: Mac 465, JVM 380, bun 140, Rust 142, lint/`tsc`/`clippy` temiz.
**Yapılmayan (2026-12-22):** (1) 10 GB iki yönde (ağ yavaştı: düz TCP telefon → Mac 4–5 MB/s, Mac → telefon 0,2–1 MB/s); (3) 30 dk Mac uykusu.)*

*(Ara sonuç, 2026-12-23, ev Wi-Fi'ı, düz TCP iki yönde ≈ 20 MB/s: **(1) geçti.** 10 000 000 000 bayt iki yönde de gitti; boyut ve SHA-256 eşit, geçmişte tek bitmiş satır, `.qpart` kalmadı. Bellek sabit: telefon → Mac'te Mac en çok 75 MB, telefon 166 MB; Mac → telefon'da 60 MB ve 182 MB. **Aşama hâlâ açık: yalnız (3) 30 dk Mac uykusu kaldı** (`sleep2mac` senaryosu hazır, henüz koşulmadı).)*

*(Ara sonuç, 2026-12-30: **(3) kaldı.** Şarjdayken Mac uyusa da ağ trafiği onu 45 sn'lik kısa uyanışlarla kaldırıyor ("Wake for network access") ve 3 GB hiç kopmadan bitiyor (SHA-256 eşit); bu yüzden senaryo **pilde** koşulur. Pilde Mac toplam 33 dk uyudu, 1054 MB korundu, telefon uyanıştan ≈ 20 sn sonra LAN'a döndü ama dosya kendiliğinden sürmedi: satır "Your Mac stopped responding" ile kalmıştı. Aşağıdaki netleştirmeye bak.)*

*(**Sonuç, 2026-12-30: geçti.** (1)–(9) doğrulandı; (3) düzeltmeden sonra gerçek uykuyla. (4)–(9) düzeltmeden önceki derlemeyle koşuldu; düzeltme yalnız 1 GiB üstü dosyanın iki QUIC denemesi de başarısız olduktan sonraki yoluna dokunur. **Bilinen kalan:** 2026-12-23'te telefon ağa yeni bağlandıktan sonra iki kez ≈ 5 sn'lik bir duraklama görüldü, tekrarlanamadı; telefonun klasöründe aynı adlı 30'dan fazla kopya olunca Android yenisini kaydetmiyor.)*

**Netleştirme (kullanıcı onaylı 2026-12-22): bayat relay penceresi.**
- **Sorun.** Telefon ağdan vedasız düşerse relay bunu 50–100 sn fark etmez (`PING_INTERVAL_MS` 50 sn). Telefon bu sürede LAN'a dönünce `FileTransportChoice.link` ikisi de bağlı görünürken relay'i seçiyordu; dosya ölü yola gidiyor ve 30 sn sonra "Your phone stopped responding" ile düşüyordu (`crossback2phone`; `CROSSBACK_SETTLE=110` ile geçiyordu).
- **Kural.** İkisi de bağlı görünürken **en yeni haber kazanır** (`PhoneLinks`, yalnız Mac; telefon zaten tek bağlantı tutar). LAN kimlik doğrulaması LAN'ı, relay'in telefon için `peer online` ya da `joined` haberi relay'i en yeni yapar; `offline` / LAN kopması sırayı değiştirmez. Relay her katılmada `peer online` yollar (eski soketin yerine geçerken de), bu yüzden bayat LAN soketi durumu bugünkü gibi relay'i seçer. Mac'in kendi relay bağlantısı yenilenirse `joined` listesi de relay sayılır: Mac uyurken relay'e geçen telefon için doğru olan budur.
- **Bilinen kalan.** Telefon LAN'dayken, bayat relay kaydı hâlâ dururken Mac'in relay soketi yenilenirse eski pencere (≤ 100 sn) bir kez daha görülebilir; bugünkü davranıştan kötü değildir.
- **Test.** Birim: `PhoneLinks` sıraları. Cihaz: `crossback2phone`, LAN dönüşünden sonra beklemeden geçmeli (betikteki `CROSSBACK_SETTLE` kaldırıldı); `cross2phone` (bayat LAN) bozulmamalı. *(2026-12-22: birim geçti, Mac paketi 468. 2026-12-23: cihazda `crossback2phone` beklemeden geçti (19 MiB'tan sürdü), `cross2phone` de geçti.)*

**Netleştirme (kullanıcı onaylı 2026-12-23): Wi-Fi dönünce telefon LAN'a dönmüyor.**
- **Sorun.** IPv6 dağıtan bir ev ağında Wi-Fi kapanıp açılınca telefon relay'de kalıyordu (cihazda en az 3,5 dk, her turda). İki kusur birlikte: (a) `LanClient` bir başarısızlığı iki kez bildiriyor (`fail()` ve ardından yeniden denemenin başındaki `open()`, ikisi de `attempt ≥ 1` ile), `ConnectionManager` ikisini de sayıyordu; Wi-Fi yeni gelmişken ilk deneme hâlâ mobil veriden çıkıp `ECONNABORTED` ile düştüğü için doğru adres tek hatada "iki kez başarısız" oluyordu. (b) Sıradaki adres mDNS'ten gelen IPv6 adresiydi; `ws://<IPv6>:port` köşeli ayraçsız geçersizdir, OkHttp `IllegalArgumentException` atıyor, istisna zamanlayıcıda yutuluyor ve istemci bir daha hiç denemiyordu.
- **Kural.** Adres defterinde yalnız hata taşıyan durum başarısızlık sayılır (deneme başına bir). IPv6 adresi URL'de köşeli ayraçla yazılır; defter ve QUIC adresi ham tutar. Bölge ekli (`%wlan0`) link-local adres deftere hiç girmez; mDNS birden çok adres verirse önce IPv4 seçilir. URL yine de kurulamazsa bu normal bir başarısız denemedir (geri çekilme ile yeniden denenir).
- **Test.** Birim: URL yazımı, defterin reddi, adres seçimi, deneme başına tek hata, geçersiz adreste istemcinin ölmemesi. Cihaz: `rejoin` (3 tur) aynı ağda geçmeli; sonra `crossback2phone` ve `cross2phone`. *(2026-12-23: JVM 388, lint/`tsc` temiz; `rejoin` 3/3, LAN Wi-Fi'dan 4,0–4,4 sn sonra döndü; diğer ikisi de geçti.)*

**Netleştirme (kullanıcı onaylı 2026-12-30): sessizce giden karşı taraf (Mac uykusu).**
- **Sorun.** Uyuyan Mac veda etmez. QUIC akışı 30 sn sonra kopar, taşıma kuralı 20 sn daha sorulur, bir QUIC denemesi daha yapılır; hepsi yaklaşık bir dakika sürer. Telefonun LAN soketi ise ölümü 60 sn'lik ping'iyle ancak 60–120 sn'de anlar. Kural bu yüzden hâlâ "LAN, QUIC" der ve 1 GiB üstü dosya beklemek yerine başarısız sayılır. Mac'te aynı açık var: Mac hiç ping atmaz, sessizce giden telefonun LAN kaydı kalır.
- **Kural (yalnız 1 GiB üstü, yani yalnız QUIC'in taşıyabildiği dosya).** İkinci deneme de olmadıysa ve kural hâlâ LAN diyorsa gönderici **LAN bağlantısından şüphelenir**: telefon LAN soketini kapatıp yeniden bağlanır, Mac telefonun soketini düşürür (canlı telefon saniyeler içinde yeniden bağlanır). Yeni bir LAN kimlik doğrulaması en çok 10 sn beklenir. Gelmezse karşı taraf gerçekten yoktur: dosya LAN'ı bekler ve dönünce kendiliğinden sürer.
- **Döngü sınırı.** Doğrulama gelirse karşı taraf ayaktadır ama QUIC olmuyordur: dosya yine bekler (hemen yeniden denenir), fakat art arda 3. kez en az 1 MiB ilerleme olmadan aynı yere gelirse eski hata cümlesiyle başarısız olur. Karşı tarafın cevap vermediği turlar sayılmaz ve sayacı sıfırlar; uzun bir uyku dosyayı düşürmez.
- **Değişmeyen.** 1 GiB ve altı: davranış aynı (hata, elle yeniden gönderince kaldığı yerden sürer). Tel biçimi ve relay değişmez.
- **Test.** Birim: `LanDoubt` kuralı (iki dilde), Mac göndericisinin bekleme / vazgeçme / iptal yolları. Cihaz: `wait2mac`, `wait2phone`, `crossback2phone`, `rejoin` bozulmamalı; `sleep2mac` pilde baştan koşulur. *(2026-12-30: Mac 478, JVM 395, lint/`tsc` temiz. Uykunun kısa benzetimi `freeze2mac` ve `freeze2phone` (alıcı uygulama SIGSTOP ile donar, 1,5 GB): dosya 71 sn'de beklemeye geçti, çözülünce kendiliğinden 97 ve 100 MiB'tan sürdü, SHA-256 eşit. `rejoin` 3/3, `crossback2phone`, `cross2phone`, `wait2mac`, `wait2phone` (1,5 GB) geçti. **Gerçek uyku (`sleep2mac`, pilde, 3 GB) geçti:** Mac toplam 34 dk uyudu (iki kısa uyanışla), dosya her seferinde bekledi, uyandırıldıktan 14 sn sonra 1377 MiB'tan kendiliğinden sürdü, SHA-256 eşit, relay hiç denenmedi, geçmişte tek bitmiş satır.)*

---

## [x] Faz 2b — Hotspot'ta doğrudan bağlantı

**Durum: plan ve aşağıdaki dört karar kullanıcı onaylı (2026-12-30).**

Telefon kendi mobil hotspot'unu yayınlıyor ve Mac ona bağlıyken ikisi aynı yerel ağdadır, ama uygulama bunu kullanmaz: her şey relay'den gider, mobil veri
harcanır ve 1 GiB sınırı geçerlidir. Bu fazda hotspot da LAN-direct sayılır; dosya (QUIC), pano, bildirim ve komutlar doğrudan gider. Büyüklük: **S–M**.
Bağımlılık: Faz 2. Faz 3'ten önce yapılır, çünkü ekran yansıtma da yalnız LAN-direct'te çalışır.

**Neden bugün olmuyor.** `ConnectionManager` LAN'ı yalnız `TRANSPORT_WIFI` geri çağrısıyla açar. Hotspot'ta telefon Wi-Fi *istemcisi* değildir; geri çağrı gelmez,
`wifiNets` boş kalır, `tryBest` ve mDNS hiç çalışmaz, `offerLanHints` Mac'in bildirdiği adresi deftere yazar ama denemez.

**Ön ölçüm (2026-12-30, Galaxy S24 Ultra, SDK 37, Mac hotspot'ta).** Telefon → Mac ping %0 kayıp, ≈ 7 ms. Düz TCP: telefon → Mac 26 MB/s, Mac → telefon 66 MB/s;
aynı indirme uygulamanın kendi kullanıcısıyla (`run-as`) 7,5 MB/s ile geçti, tek ölçüm. 70 MB aktarılırken bütün mobil arayüzlerin toplamı 134 KB arttı. Hotspot
`swlan0` arayüzü, /24. **Ölçülmeyen:** QUIC, uygulama servisinin içinden bağlantı, arayüzün uygulamadan görünmesi, hotspot kapanınca soketlerin davranışı, mDNS.

**Kapsam dışı.** Ortak ağ yokken geçici ağ kurup aktarma (AirDrop / Quick Share benzeri): `RoadMap.md`'ye yazılır, kendi spike'ı ve onayı gerekir. Relay'in QUIC'e
geçmesi: yapılmaz (veri yine internetten geçer; 1 GiB sınırı WebSocket'in değil bizim kararımız). USB ve Bluetooth paylaşımı hedef değildir; kural onları da
kapsarsa engellenmez ama test edilmez.

**Onaylanan kararlar.**
1. **Sıra:** Faz 2b, Faz 3'ten önce; `v0.14.0-beta.2`'ye girer. `beta.1` değişmez.
2. **Kapsam:** Hotspot'ta yalnız dosya değil, bütün trafik doğrudan gider (telefon zaten tek bağlantı tutar). Ayar düğmesi yok.
3. **Kural:** "Hotspot açık mı" diye gizli bir API'ye bakılmaz; "Mac'in adresi, telefonun kendi yerel arayüzlerinden birinin ağında mı" diye bakılır (2b.2).
4. **İnternetsiz bulma:** Yalnız mevcut yollarla (son çalışan adres, mDNS) yapılır. İkisi de yetmezse yeni bir bulma yöntemi eklenmez, sonuç ve seçenekler
   ayrıca onaya sunulur.

### [x] 2b.1 Ölçüm ve kapı

**Amaç.** Kodu yazmadan önce, tasarımın dayandığı ama henüz ölçülmemiş davranışları cihazda görmek.

**Yapılacaklar.** Debug derlemede, mevcut debug alıcısına eklenen bir eylemle (yayınlık sürüme girmez):
1. `NetworkInterface` uygulamadan `swlan0`'ı, IPv4'ünü ve önek uzunluğunu veriyor mu; hangi arayüzler `ConnectivityManager` ağlarına ait (mobil, VPN)?
2. `WIFI_AP_STATE_CHANGED` yayını uygulamaya geliyor mu, kayıt olunca son durumu hemen veriyor mu? Belgelenmemiş bir yayındır; gelmezse 2b.3'teki yedek yol kullanılır.
3. Uygulama servisinden Mac'e `LanClient` doğrulaması ve bir QUIC dosyası (100 MB, iki yönde), ağa özel soket bağlama olmadan.
4. Hotspot kapatılınca açık LAN soketi ve QUIC oturumu kaç saniyede düşüyor?
5. Mac hotspot'tan çıkıp girince aynı IP'yi alıyor mu; telefon hotspot'u kapatıp açınca ağ aralığı değişiyor mu?
6. `NsdManager`, hotspot'taki Mac'i buluyor mu; Mac telefonu varsayılan ağ geçidi olarak görüyor mu?

**Testler (beklenen sonuç).** Her satır için ölçülen değer yazılır. **Kapı:** (1) ve (3) geçmezse faz durur ve kullanıcıya sunulur. (2), (4), (5), (6) yalnız 2b.3 ve
2b.4'ün yolunu seçer.

**Bitti ölçütü.** Altı sorunun cevabı burada; seçilen yollar 2b.3 ve 2b.4'e işlenmiş.

*(Ara sonuç, 2026-12-30, Galaxy S24 Ultra (SDK 37), Mac Debug: **kapı geçti.** (1) `NetworkInterface` hotspot arayüzünü veriyor (/24, özel adres); `ConnectivityManager` onu da `TRANSPORT_WIFI` taşıyan bir ağ olarak listeliyor, ama bugünkü geri çağrı onun için gelmiyor. İki hücresel arayüz de **özel IPv4** taşıyor (/29, /30) ve noktadan noktaya görünmüyor: eleme ancak ağ türünden yapılabilir. (2) `WIFI_AP_STATE_CHANGED` kayıt anında son durumu vermiyor. (3) Servis Mac'e 63 ms'de doğrulandı; QUIC echo geçti; 100 MB iki yönde QUIC ile gitti, SHA-256 eşit, ağa özel soket bağlama gerekmedi. Mobil veri: 100 MB'ta uygulamanın kendi sayacı 12 KB (arayüz sayacı yanıltıcı, başka uygulamalar da sayılıyor; 2b.6'da **uygulama bazında** sayılır). (6) `NsdManager` Mac'i 0,2 sn'de buldu: 2b.4 mDNS ile yapılabilir. (2) Yayın hotspot kapanıp açılırken de **hiç gelmedi**: kullanılmaz. (4) Hotspot kapanınca LAN soketi **anında** hata verdi, relay'e dönüş aynı saniyede başladı, arayüz 0,2 sn içinde kayboldu; ayrıca izlemeye gerek yok. QUIC oturumu o sırada kapalıydı, aktarım ortasında kapanma 2b.6'da denenir. (5) Mac 1 dk 44 sn sonra aynı IP'yi, aynı ağ aralığında aldı (tek deneme); telefon, Mac adres aldıktan 23 sn sonra `LanClient`'ın kendi geri çekilmesiyle bağlandı, 2b.3'ün ≤ 10 sn hedefi için bu yetmez. **Yan bulgu:** hotspot kapalıyken `LanClient` Mac'in özel adresini mobil veri üzerinden denemeyi sürdürdü; 2b.3 erişilemeyen adresi denemeyi bırakmalı.)*

### [x] 2b.2 Erişilebilirlik kuralı

**Amaç.** Bir Mac adresinin şu an doğrudan denenmeye değer olup olmadığını tek ve saf bir kuralla söylemek.

**Yapılacaklar.**
1. `LocalReach` (Kotlin, saf): girdi arayüz listesi (`ad, açık mı, loopback mı, noktadan noktaya mı, IPv4/önek, hücresel ya da VPN mi`) ve bir adres; çıktı "erişilebilir"
   ya da değil. Kural: arayüz açık, loopback ve noktadan noktaya değil, hücresel ya da VPN ağına ait değil, adresi özel IPv4, öneki /16–/30 ve Mac'in adresi aynı ağda;
   telefonun kendi adresi, ağ ve yayın adresleri değil.
2. **Hücresel ağ neden elenir:** operatörler de `10.x` dağıtır. Elenmezse Mac'in özel adresi operatörün ağında aranır; hem boşa deneme hem de ağa sızıntı olur.
3. Android bağdaştırıcısı arayüzleri okur; hata ya da boş liste "erişilemez" demektir. Hiçbir adres ya da arayüz adı loglanmaz, yalnız sayı ve durum.

**Dosyalar.** Yeni `LocalReach.kt` ve testi. Mac tarafı ve tel biçimi değişmez: Mac hotspot'taki `en0` adresini `stat.lan` ile zaten bildirir.

**Testler (beklenen sonuç).** Birim: /24, /28, /16 ve sınırları (bir adres içeride/dışarıda), kendi adresi, yayın adresi, hücresel `10.x`, VPN, kapalı arayüz, iki arayüzün
çakışması, IPv6, boş liste. Log gizliliği denetimi temiz.

**Bitti ölçütü.** Kural her dalıyla testli; cihazda hotspot'taki Mac için "erişilebilir", mobil veride "değil" diyor. *(Sonuç, 2026-12-30: **geçti.** `LocalReach` (saf) ve `LocalInterfaces` (okuyan yarı); JVM 408, log gizliliği temiz. Bir yerel arayüz ile hücresel ağ aynı aralığı kullanırsa yerel olan geçerlidir. Cihazda hotspot açıkken: Mac "erişilebilir"; operatör ağındaki komşu adres, başka bir ev ağı adresi ve telefonun kendisi "değil". Kural henüz hiçbir yerde kullanılmıyor: 2b.3.)*

### [x] 2b.3 Bağlantı yöneticisi

**Amaç.** `ConnectionManager`'ın LAN'ı Wi-Fi istemcisiyken de hotspot yayınlarken de kullanması.

**Yapılacaklar.**
1. "LAN mümkün" = Wi-Fi ağı var **ya da** defterdeki bir adres `LocalReach`'e göre erişilebilir. `wifiNets.isNotEmpty()` kullanan her yer bu tek soruya geçer.
2. **Ne zaman denenir:** Mac adresini bildirince (`offerLanHints`), hotspot açılınca (2b.1'e göre yayın; yoksa yalnız Mac'in bildirimi ve relay'e her bağlanış) ve servis
   başlarken son çalışan adres için. Sürekli yoklama yapılmaz.
3. Hotspot yolunda yalnız erişilebilir adresler denenir; Wi-Fi istemcisiyken bugünkü davranış aynen kalır (yönlendirilmiş ağlar bozulmasın).
4. **Kopma:** hotspot kapanınca bağlantı bugünkü kayıp yoluyla biter (`onLanLost`, relay'e dönüş, QUIC oturumu kapanır). Soketler kendiliğinden hızlı düşmüyorsa
   (2b.1/4) hotspot yayını ya da arayüzün kaybolması bağlantıyı düşürür.
5. **İkisi birden** (telefon hem Wi-Fi'da hem hotspot açık): Wi-Fi'ın gitmesi hotspot üzerinden kurulu bağlantıyı düşürmez. Tek bağlantı kuralı korunur.
6. mDNS'in çoklu yayın kilidi hotspot'ta yalnız 2b.4 gerektiriyorsa ve yalnız LAN bağlı değilken tutulur (pil).

**Dosyalar.** `ConnectionManager.kt`, `ClipForegroundService.kt` (varsa yayın kaydı); karar mantığı test edilebilsin diye saf bir sınıfa ayrılır.

**Testler (beklenen sonuç).** Birim: Wi-Fi/hotspot açılma, kapanma ve sıra birleşimleri; erişilemeyen bildirim denenmez; Wi-Fi gidince hotspot bağlantısı kalır. Cihaz: hotspot'a
bağlı Mac'e ≤ 10 sn'de doğrudan bağlanır, relay bırakılır; hotspot kapanınca ≤ 15 sn'de relay'e döner; 1 dakikada bağlantı sayısı 1 (gidip gelme yok).

**Bitti ölçütü.** Hotspot'ta bağlantı "LAN", dosyalar QUIC ile gidiyor; Wi-Fi davranışı değişmedi (`rejoin`, `nomdns`, `crossback2phone`, `cross2phone`).

*(Ara sonuç, 2026-12-30: **aşama açık, yalnız Wi-Fi regresyonu kaldı.** Kod: karar saf `LanTargets` sınıfında (`Dial` / `Keep` / `Stop`), `ConnectionManager.tryBest()` uyguluyor; JVM 419, log gizliliği temiz. **Cihaz (hotspot):** daha önce bağlanmış Mac'e üç açılışta da < 0,1 sn'de doğrudan, relay'e hiç gitmeden; adres unutturulunca 6,7 ve 13,9 sn (önce relay'e bağlanıp Mac'in bildirimini bekliyor: ≤ 10 sn hedefi ilk tanışmada her zaman tutmuyor, 2b.4'ün mDNS'i kısaltmalı); 300 MB iki yönde QUIC, SHA-256 eşit, uygulamanın mobil verisi 0 KB. Hotspot kapanınca 0,2 sn'de relay'e dönüş başladı, 8 sn sonra erişilemeyen adres bırakıldı; açılınca Mac adres aldıktan 6,7 sn sonra doğrudan bağlantı, tek doğrulama. **Yan bulgu (bu aşamanın kodu değil):** yayınlık Mac uygulaması normal yoldan kapatılınca telefon LAN soketinin kapandığını duymuyor (3/3; Debug derlemede ve `kill` ile duyuyor); ping zaman aşımına kadar bağlantı ölü kalıyor ve o arada gönderilen 1 GiB altı dosya "Your Mac stopped responding" ile düşüyor. **`beta.1` dalında düzeltildi** (`LanServer.sayGoodbye`; imzalı derlemede 3/3 anında duyuldu, kapanış 0,1 sn).)*

*(Sonuç, 2026-12-31: **geçti.** Normal Wi-Fi'da regresyon yok: `rejoin` 3/3 (3,9–4,3 sn, gidip gelme yok), `nomdns` (bildirim ve hatırlanan adres yolları, 4,0 sn), `cross2phone` ve `crossback2phone` (SHA-256 eşit, 19 MiB'tan sürdü). İlk tanışmada ≤ 10 sn hedefi 2b.4'e kalıyor.)*

### [x] 2b.4 İnternetsiz bulma

**Amaç.** Mobil veri kapalıyken ya da relay hiç ayarlanmamışken hotspot'taki Mac'i bulmak; internet varken de ilk tanışmayı hızlandırmak (2b.3: 7–14 sn).
*(Yeniden yazıldı, kullanıcı onaylı 2026-12-31: hotspot'un açıldığını öğrenmenin resmî yolu bulundu.)*

**Kararlar.**
1. **Telefon kendi arayüzlerine 10 sn'de bir bakar** *(değişti, kullanıcı onaylı 2026-12-31; resmî haber API 37'yi hedeflemek istiyor, aşağıdaki ara sonuca bak)*. Yalnız Mac'e doğrudan bağlı
   değilken **ve** Wi-Fi istemcisi değilken. Radyo ve internet kullanmaz; işlemci uyurken zamanlayıcı da durur. Bu, "sürekli yoklama yapılmaz" kararının tek istisnasıdır. Kazanç: Android 11 ve üstünün
   hepsinde çalışır, Android 15 sınırı kalkar.
2. **mDNS, hotspot açık ve Mac bağlı değilken sürer** (Wi-Fi'daki kuralın aynısı), bağlanınca ya da hotspot kapanınca durur. Süre sınırı yok: Mac dakikalar sonra da katılabilir.
   Çoklu yayın kilidi hotspot'ta alınmaz; onsuz çalışmazsa alınır ve buraya yazılır.
3. **Adres sırası:** önce telefonun şu anki ağında olan adres, hiçbiri değilse bugünkü sıra. Hotspot'tan eve dönünce bayat hotspot adresiyle vakit kaybedilmez.

**Yapılacaklar.**
1. `LocalReach.ownNetwork`: açık, loopback / noktadan noktaya / hücresel / VPN olmayan, internet veren bir ağa ait olmayan (yani telefonun katılmadığı, kendi kurduğu) ve özel IPv4 taşıyan bir arayüz
   var mı? `LocalInterfaces` bu "katılınmış ağ" bilgisini de okur.
2. `LanTargets`: `onHotspot`, `wantsDiscovery(linked)`, `decide()` içinde erişilebilir adrese öncelik.
3. `ConnectionManager`: yalnız gerektiğinde çalışan 10 sn'lik bakış; dağınık arama başlatma/durdurma çağrıları tek `updateDiscovery()`'ye iner; mDNS'in bulduğu adres deftere eklenir ve
   yalnız denenebilir ise (`mayDial`) denenir.
4. `LanDiscovery`: çoklu yayın kilidi parametre olur (Wi-Fi'da evet, hotspot'ta hayır).

Mac tarafı, tel biçimi ve relay değişmez. Ağ taraması yapılmaz; karar 1 dışında yoklama yoktur.

**Testler (beklenen sonuç).** Birim: `ownNetwork`, `LanTargets` sıraları (hotspot, Wi-Fi, ikisi birden, eve dönüş, yönlendirmeli ağ, bağlıyken arama yok). Cihaz, normal Wi-Fi: `rejoin`, `nomdns`,
`cross2phone`, `crossback2phone`. Cihaz, hotspot: adres unutturulmuş ve internet varken ≤ 5 sn; **adres unutturulmuş ve mobil veri kapalıyken ≤ 15 sn**; hatırlanan adres ve mobil veri kapalıyken
≤ 15 sn; kapat-aç sonrası Mac ağa girdikten ≤ 10 sn sonra; hotspot kapalıyken arama yok. Ağ aralığı değişirse yine bulunup bulunmadığı ölçülüp yazılır.

**Bitti ölçütü.** İnternetsiz bağlanma çalışıyor ya da sınırı ölçülmüş, belgelenmiş ve kullanıcıya sunulmuş.

*(Ara sonuç, 2026-12-31: **kapı geçmedi, karar 1 geçersiz.** Hotspot'un ağı `WIFI` ve `LOCAL_NETWORK` taşıyor, isteğimiz sistemde doğru kayıtlı, ama haber gelmiyor. Neden: Android, Thread dışındaki yerel ağları
yalnız **API 37'yi hedefleyen** uygulamalara eşleştiriyor (telefonda `ENABLE_MATCH_NON_THREAD_LOCAL_NETWORKS; enableSinceTargetSdk=37`); biz 36'yı hedefliyoruz. API 37'yi hedeflemek yerel ağ için
çalışma zamanı izni de getirir. **Geçen ölçümler:** kilitsiz mDNS Mac'i 65 ms'de buldu; arayüzlere bir bakış 1,4–1,6 ms işlemci zamanı (radyo yok). **Yazılan kodun kalanı** (`updateDiscovery`, adres sırası, `mayDial`)
birim testlerinden (423) ve Wi-Fi regresyonundan (`rejoin` 3/3, `nomdns`, `cross2phone`, `crossback2phone`) geçti. Haberin yerine ne konacağı kullanıcı kararını bekliyor.)*

*(Ara sonuç 2, 2026-12-31, 10 sn'lik bakışla: JVM 426 test. **Geçti:** hotspot kendiliğinden görüldü; adres unutulmuş + internet var 3/3 (0,2 / 2,2 / 0,2 sn); adres hatırlanıyor + internet yok 2/2 (≤ 0,1 sn);
internetsiz bağlantı 20 sn boyunca sabit; hotspot kapanınca arama ve adres denemesi durdu, açılınca hotspot göründükten 0,1 sn sonra bağlandı (adres ve aralık aynı kaldı).
**Geçmedi:** adres unutulmuş + internet yok ilk koşuda 1/3. Mac o sırada hotspot'taydı ve telefondan 37 sn boyunca hiç bağlantı denemesi almadı, yani telefon onu mDNS'te görmedi; telefon kaydı silindiği için
**neden bilinmiyor**. Sonraki ayrıntılı koşuda aynı arama üst üste 48/48 (≤ 1 sn) çalıştı, ardından Mac Wi-Fi menüsünden başka ağa geçtiği için kalanlar sayılmadı. Aşama, kaçan arama iki uçtan kayıtla
incelenmeden ve değişen `ConnectionManager` için Wi-Fi regresyonu yeniden koşulmadan kapanmaz.)*

*(Ara sonuç 3, 2026-12-31: iki uçtan kayıtlı koşu, mobil veri üç kez kapatılarak: adres unutulmuş + internet yok **75/75** (ortanca 0,16 sn, en yavaş 1,33 sn, sınır 15), hepsi mDNS ile. Mac hotspot'tayken yapılan
bütün internetsiz aramalar: 124/126. İlk koşudaki iki kaçırma yeniden üretilemedi, nedeni bilinmiyor; o koşuda telefon 37 sn sonra kendiliğinden bağlandı. Kalan: normal Wi-Fi regresyonu.)*

*(Sıra değişikliği, kullanıcı onaylı 2026-12-31: normal Wi-Fi regresyonu (`rejoin`, `nomdns`, `cross2phone`, `crossback2phone`) ofis ağına bırakıldı, çünkü şu an uygun bir Wi-Fi yok. 2b.5 ve 2b.6'nın hotspot testleri
bundan önce yapılabilir. **2b.4 bu regresyon geçmeden kapanmaz ve beta.2 çıkmaz.** Regresyon kod düzeltmesi gerektirirse 2b.6'nın etkilenen testleri tekrarlanır.)*

*(Sonuç, 2026-12-31: **normal Wi-Fi regresyonu bugünkü kodla geçti**, <campus Wi-Fi> üzerinde: `rejoin` 3/3 (Wi-Fi geri geldikten 4,1–4,6 sn sonra, gidip gelme yok), `nomdns` (hatırlanan adresle 4,0 sn, sınır 8),
`cross2phone` ve `crossback2phone` (QUIC 19 MiB'tan sürdü), SHA-256'lar eşit; test uygulamasının mobil verisi 161 MB. Kod düzeltmesi gerekmedi. **Bilinen açık not, kullanıcı onaylı:** internetsiz 126 aramanın
2'sinde telefon Mac'i 15 sn içinde bulamadı (37 sn sonra kendiliğinden bağlandı); nedeni bilinmiyor, sonraki 123 aramada tekrarlamadı. Yeniden görülürse iki uçtan kayıtla incelenir.)*

### [x] 2b.5 Dokümantasyon

**Yapılacaklar.** `TECHNICAL.md` (§5.1 bağlantı seçimi, §5.6), `mobile/CLAUDE.md`, kök `CLAUDE.md`; `release-notes/v0.14.0-beta.2.md` (hotspot sınırı kalkar) ve `CHANGELOG.md`;
`RoadMap.md`'ye "ortak ağ yokken aktarım" maddesi. `README.md` yayınlanan sürümü anlattığı için kararlı sürüme kadar değişmez.

**Bitti ölçütü.** Dokümanlar koddaki davranışla aynı.

*(Bitti, 2026-12-31. `TECHNICAL.md` §2, §5.1 (yeni "The phone's own Mobile Hotspot" maddesi), §5.6, §10, §11, §13 ve dosya haritası; kök ve `mobile/` `CLAUDE.md`; `CHANGELOG.md`; `release-notes/v0.14.0-beta.2.md`;
`RoadMap.md` ("ortak ağ yokken aktarım" maddesi zaten vardı, hotspot maddesi güncellendi). Yazılanlar kodla karşılaştırıldı. Mac kodu beta.1'den beri değişmedi. **2b.6'dan sonra tekrar bakılacak:** sürüm
notundaki ölçüler (bugün 100–300 MB'lık dosyalara dayanıyor), pano / bildirim / SMS'in hotspot'ta doğrudan gittiği cümlesi ve bilinen sınırlar. **Yayın öncesi karar:** beta.2'de yeni bir DMG de çıkacak mı.)*

### [x] 2b.6 Faz 2b genel testi

Hotspot'u test betiği açıp kapatamayabilir; o adımları kullanıcı yapar. **Beklenen sonuç:**
1. **3 GB** iki yönde hotspot üzerinden QUIC ile gider, SHA-256 eşit; mobil veri sayacı 3 GB'ta en çok **10 MB** artar (Mac'in kendi internet kullanımı kapalıyken).
2. Aktarımın ortasında hotspot kapanınca 1 GiB üstü dosya bekler, açılınca kendiliğinden kaldığı yerden sürer; 1 GiB altı relay'den devam eder.
3. Normal Wi-Fi → hotspot → normal Wi-Fi geçişinde bağlantı her seferinde doğrudan yola döner.
4. Pano (metin, resim), bildirim, SMS, medya ve kilit hotspot'ta doğrudan çalışır. Otomatik pano okuma Kablosuz hata ayıklama istediği için hotspot'ta bugünkü sınırında kalır.
5. İnternetsiz senaryo (2b.4) geçer.
6. Regresyon: `rejoin`, `nomdns`, `cross2phone`, `crossback2phone`, `wait2mac`, `wait2phone`, `freeze2mac`; bütün birim paketleri.
7. Eski (0.13.0 ve beta.1) Mac ile bağlantı bozulmaz.

*(Ara sonuç, 2026-12-31, <campus Wi-Fi>: **6. maddenin cihaz testleri geçti.** `rejoin`, `nomdns`, `cross2phone`, `crossback2phone` (2b.4'ün sonucunda). `wait2mac` ve `wait2phone`, 3 GB: Wi-Fi ≈ 200 MB'ta kesildi, dosya
bekledi, relay ayaktayken hiçbir şey gelmedi, Wi-Fi dönünce kendiliğinden 192 MiB'tan sürdü. `freeze2mac`, 1,5 GB: donmadan 70 sn sonra bekledi, çözülünce 1 sn'de 97 MiB'tan sürdü. Üçünde de SHA-256 eşit; üçü birlikte
0,2 MB mobil veri. **Birim paketleri geçti:** Mac 478, JVM 426 (2 atlanan = elle kanıt), Rust 142 + `clippy`, bun 143, `lint`, `tsc`, relay `typecheck`, log gizliliği 135 dosya. **7. madde geçti:** Mac kodu beta.1'den beri aynı,
yani yukarıdaki koşular beta.1 Mac'iyle uyumu da gösterir; 0.13.0 Mac (imzalı DMG'den) ile doğrudan bağlantı, iki yönde metin, 20 MB dosya (WebSocket, SHA-256 eşit) ve telefonun "bu Mac QUIC bilmiyor" kararı doğru.
**Kalan: hotspot isteyen 1–5. maddeler.** Betiği hazır ve özellik kısmı Wi-Fi'da prova edildi; hotspot'u telefonun ayar ekranından kendisi açıp kapatır, kullanıcı yalnız Mac'i hotspot'a bağlar. Kilit için debug alıcısına `LOCK_MAC` eklendi.)*

*(Sonuç, 2026-12-31: **geçti, Faz 2b kapandı.** Hotspot 5 GHz, Galaxy S24 Ultra, Mac Debug. **1.** 3 GB telefon → Mac 72 sn, Mac → telefon 74 sn (≈ 41 MB/s), SHA-256 eşit, uygulamanın mobil verisi 12 KB ve 0 KB. **2.** 1,5 GB: hotspot
≈ 200 MB'ta kapandı, dosya bekledi, Mac'in interneti varken relay hiç denenmedi, hotspot dönünce kendiliğinden 201 MiB'tan sürdü. 300 MB: hotspot 9 MB'ta kapandı, 31 sn sonra relay'den sürüp tamamlandı; SHA-256'lar eşit. Relay yolu
base64 taşıdığı için kalan 291 MB **406 MB** mobil veri harcadı. **3.** Wi-Fi → hotspot (2 sn) → hotspot (4 ve 1 sn) → Wi-Fi (2 sn): her seferinde doğrudan. **4.** Mobil veri ve internet yokken iki yönde metin ve resim, bildirim, pil, medya
oturumu, SMS yansıması; kilit ayrı koşuda, bağlantı doğrudanken. Mac'teki medya kartına gözle bakılmadı, SMS yanıtı (gerçek mesaj gönderir) denenmedi. **5.** Adres unutulmuş + internet yok: 1 sn'de bağlandı.
**İlk koşu yarıda kesildi, neden test betiğiydi:** `quic-device-test.sh` çıkışta telefonun Wi-Fi'ını açıyor; telefon hem Wi-Fi'da hem hotspot'ta kalınca hotspot'u 5 GHz'ten 2,4 GHz'e taşıdı. Bu hâlde QUIC 3–7 MB/s, düz TCP 4–5 MB/s:
yavaşlık banttan. **Açık not:** geçiş anında aktarım bir kez 6–8 dk neredeyse durdu, sonra kendiliğinden sürdü; aynı an bir kez daha üretildi, durma olmadı. Mac uyumamıştı (güç kaydı); nedeni bilinmiyor.)*

---

## [x] Faz 3 — Ekran yansıtma (video pipeline)

Bu fazda kurulan video pipeline'ı (encoder → framing → stream → decoder) Faz 5'teki kamera da aynen kullanır. Büyüklük: **L**.
Bağımlılık: Faz 1; Faz 0 kapıları ("60 stream/sn", "encode ≤ 30 ms"), ikisi de **geçti** (0.12). Yalnız LAN-direct.

### [x] 3.1 Servis kararı ve manifest

**Amaç.** Ekran yakalama için gereken foreground service tipini ve izinleri eklemek (mevcut servis `specialUse|connectedDevice`).
*(Ayrıntılandı, kullanıcı onaylı 2027-01-01.)*

**Kararlar.**
1. Medya oturumları için **ayrı bir servis**. Mevcut servis `START_STICKY` ile kendiliğinden yeniden başlar, yakalama ise onaysız başlayamaz; ayrı olunca yakalamadaki bir hata pano ve dosya
   aktarımına dokunamaz, tip de iş bitince bırakılır.
2. Adı **`CaptureService`** (`MediaSessionService` değil): projede `MediaSessionTracker` / `MediaMirror` "telefonda çalan müzik" demek, Android'in de o adda başka bir sınıfı var.
3. **`startForegroundService` ile değil `startService` ile başlatılır**, servis ön plana kendisi geçer. Tip reddedilirse `startForegroundService` sözü tutulamaz ve sistem bütün süreci kapatır (pano ve dosya dahil).
4. `MediaProjection` bu aşamada alınır ve bırakılır (sıranın kanıtı); görüntü alınmaz.

**Yapılacaklar.**
1. Manifest: `FOREGROUND_SERVICE_MEDIA_PROJECTION` ve `foregroundServiceType="mediaProjection"` servisi (kamera/mikrofon tipleri ve izinleri Faz 5'te eklenir).
2. `CaptureStart` (saf): onay sonucu, onay verisi, zaten çalışıyor mu → `Start` / `NoConsent` / `Busy`. Onaysız istek servise ulaşmaz.
3. `CaptureService`: bildirim → `startForeground(MEDIA_PROJECTION)` → `getMediaProjection` → `registerCallback`; her hata yakalanır. `START_NOT_STICKY`. Durma tek yerden: bildirimdeki Stop, `stop()`, `onStop`, servisin kapanması.
4. Yalnız debug: onay penceresini açan `CaptureProbeActivity`, alıcıda `CAPTURE_BARE` (onaysız deneme) ve `CAPTURE_STATUS`.
5. `ClipForegroundService`'in mevcut tipi, ömrü ve kodu değişmez.

**Dosyalar.** `modules/selfadb/android/src/main/AndroidManifest.xml`, `quic/CaptureStart.kt`, `quic/CaptureService.kt`, `src/debug/`.

**Testler (beklenen sonuç).** Birim: `CaptureStart`'ın bütün dalları; release manifest'te yalnız 1 yeni izin, debug parçaları yok. Cihaz: onaysız başlatma servise ulaşmaz; denetim atlanınca sistem reddeder ve 20 sn sonra süreç
aynıdır; vazgeçince hiçbir şey başlamaz; onayla servis `mediaProjection` tipiyle ön planda, pano servisinin tipi aynı; bildirimden Stop ve ekran kilidi yakalamayı bitirir, pano servisi sürer; süreç ölürse yakalama geri
gelmez, pano servisi gelir; sonunda doğrudan bağlantı ve iki yönde metin çalışır.

**Bitti ölçütü.** Medya servisi manifestte ve doğru sırayla başlatılabilir; karar yazılı.

*(Sonuç, 2027-01-01, Galaxy S24 Ultra, Android 17: **geçti.** JVM 431 (2 atlanan = elle kanıt), `lint`, `tsc`, log gizliliği 137 dosya; release manifest'te yalnız `FOREGROUND_SERVICE_MEDIA_PROJECTION` yeni, debug parçası yok. Cihazda:
onaysız istek servise ulaşmadı; denetim atlanınca Android `SecurityException` ile reddetti ve 20 sn sonra süreç aynıydı; vazgeçince hiçbir şey başlamadı; onayla servis tip `0x20` ile ön planda, pano servisi `0x40000000`'da kaldı;
bizim Stop'umuz, Android'in kendi durdurma düğmesi ve ekran kilidi (1 sn) yakalamayı bitirdi; süreç ölünce pano servisi geri geldi, yakalama gelmedi. Çökme yok.
**3.2'ye kalan bulgular:** (1) ekran kilidi yalnız **sanal ekranı olan** bir yakalamayı bitirir: onay ile ilk `createVirtualDisplay` arasında kilitlenen telefonda yakalama açık kalır, 3.2 bu aralığı kendisi kapatmalı;
(2) Android bildirim panelinde kendi durdurma düğmesini de gösteriyor, bizim Stop'umuz onun yanında ikinci düğme oluyor: gerekli mi, 3.2'de karar verilir. Bizim Stop'umuz debug komutuyla, bildirimin kendi eylemi
tetiklenerek denendi.)*

### [x] 3.2 Oturum ve izin akışı

**Amaç.** Mac'in ekran yansıtma isteği → telefonda bildirim → kullanıcı onayı → oturum. Görüntü yok (3.3–3.6).
*(Ayrıntılandı, kullanıcı onaylı 2027-01-01.)*

**Kararlar.**
1. Cast, faz bitene kadar **yalnız debug derlemelerde**: release'de Mac düğmesi "Soon" kalır, telefon isteği `unsupported` ile reddeder.
2. Boşta duran `file` oturumunu Mac kapatıp `cast` ister; gerçekten bir dosya gidiyorsa aktarım bozulmaz, istek açık mesajla yapılmaz. Yayın açıkken dosyalar aynı oturumdan gider.
3. Onay penceresi yalnız tüm ekranı sunar; "tek uygulama" 3.7'de.
4. `max_res`, `fps`, `codecs` bu aşamada `q.req`'e **girmez**, onları kullanan kodla birlikte 3.3'te tasarlanır. Tel biçimi değişmez.
5. Bizim bildirimimizdeki Stop yalnız API 36 altında: üstünde Android kendi düğmesini gösterir.
6. Görüntü başlamadan ekran kapanırsa yakalama biter (3.1 bulgusu: kilit, sanal ekranı olmayan yakalamayı durdurmuyor).

**Yapılacaklar.**
1. Telefon: `QuicSession`'a `AwaitingUser`, `consentKinds`, `AskUser` / `StopAsking`, `userAnswered`. Ret `denied`, cevapsızlık 60 sn'de `timeout`; `q.end` soruyu kapatır. `CastPrompt`: yüksek önemli bildirim (1007, **Decline**),
   yakalama ile oturumu birbirine bağlar. `CastConsentActivity`: bildirim dokunuşuyla açılır (arka plandan activity açma kısıtı), istek düşerse kapanır.
2. Sıra: onay → `CaptureService.start` → yakalama başladı → `q.accept`. Başlamazsa `denied`; onay geç kalırsa yakalama hemen bırakılır.
3. Mac: oturum türünü bilir, `cast` için 30 sn boşta kuralı yok (duran ekran veri üretmez; kopmayı QUIC keep-alive yakalar). `QuicServer.requestCast`, `CastStatus` (saf cümleler), `CastController` (istek, durdurma, 5 sn sonra
   ipucu), Overview'daki "Cast Screen" kutusu.
4. **Sonlandırma yönü (0.3 bulgu 5):** Mac kapattığında `q.end` `cmd` + oturum stream'inde `END\n`; bağlantıyı **telefon** kapatır ve yakalamayı durdurur. Telefon yönündeki sonlandırma telefonun kendi kapatmasıdır.

**Dosyalar.** `quic/QuicSession.kt`, `quic/QuicManager.kt`, `quic/CastPrompt.kt`, `quic/CastConsentActivity.kt`, `quic/CaptureService.kt`; Mac `Quic/QuicSession.swift`, `Quic/QuicListener.swift`, `Quic/CastStatus.swift`,
`Quic/CastController.swift`, `OverviewPage.swift`; `mobile/scripts/quic-device-test.sh cast`.

**Testler (beklenen sonuç).** Birim: Kotlin sorma / evet / hayır / 60 sn sınırı / Mac'in vazgeçmesi / yinelenen istek / bağlantı kopması / geç onay / beklerken dosya isteği; Swift `cast` 30 sn'de kapanmaz `file` kapanır, boşta dosya oturumunun
yerini alma, her bitişin cümlesi. Cihaz: onayla oturum açılır; 40 sn boşta açık kalır; yayında iki yönde dosya; Mac'ten durdurma ≤ 2 sn; telefondan durdurma Mac'te görünür; Decline ve iptal; 60 sn cevapsız; Mac'in vazgeçmesi ≤ 2 sn'de
soruyu kaldırır; onaydan sonra ekran kapanınca biter; Wi-Fi kapanınca iki uç da biter, Wi-Fi yokken istek telefona gitmez; dosyadan hemen sonra istek çalışır, dosya giderken açıkça reddedilir; beta.2 telefonda "güncelle" mesajı.

**Bitti ölçütü.** İstek → onay → QUIC oturumu zinciri çalışıyor; durdurma iki yönde temiz.

*(Sonuç, 2027-01-01, Galaxy S24 Ultra (Android 17) ve Mac Debug, <campus Wi-Fi>: **geçti.** Birim: JVM 447 (2 atlanan = elle kanıt), Mac 490, bun 148, `lint`, `tsc`, log gizliliği 139 dosya. Cihaz (`quic-device-test.sh cast`, `castold`): dosyadan
hemen sonra istek boşta oturumun yerini aldı; 42 sn boşta açık kaldı; yayında iki yönde 50 MB, SHA-256 eşit; Mac'ten durdurma 0,5 sn; telefondan durdurma, iptal, Decline, ekran kapanması ve Wi-Fi kopması Mac'te doğru cümleyle
göründü; Mac vazgeçince Android'in onay penceresi 0,1–0,4 sn'de kapandı; 60 sn cevapsızda iki taraf da bıraktı; dosya giderken istek geri çevrildi, 300 MB sağlam; beta.2 telefonda "güncelle" mesajı. Release manifest'te onay
ekranı dışarıya kapalı, debug parçası yok.
**Yapılırken eklenenler:** telefondan durdurunca bağlantı `q.end`'den 300 ms sonra kapanıyor (hemen kapanınca Mac "bağlantı koptu" sanıyordu); `q.end` LAN dışından gelirse Mac bunu kopma sayıyor. Yedekleme işareti testi
(`theFlagIsSetAgain…`) yük altında kalıyordu: macOS işareti çağrıdan ~10 ms sonra yazıyor, test artık kısa süre bekliyor; uygulama değişmedi. Mac'teki Cast kutusunun görünümüne gözle bakılmadı.)*

### [x] 3.3 Encoder (Android)

**Amaç.** Düşük gecikmeli H.264 üretmek. Kareler bu aşamada telefonda üretilir ve ölçülür, Mac'e gitmez (3.4).
*(Ayrıntılandı, kullanıcı onaylı 2027-01-01.)*

**Kararlar.**
1. Mac'in isteği `q.req`'e girer: `codecs`, `fps`, `max_res` (kısa kenar, px). Üçü de isteğe bağlı; eksik ya da bozuk alan varsayılanla geçer (h264, 60, 1080), istek bu yüzden reddedilmez. Son söz telefonun.
2. Mac h264, 1080, 60 ister. HEVC çalışır durumda ama istenmez; çözme gecikmesi 3.6'da ölçülünce karar verilir.
3. Yayın sürerken telefonun ekranı kendiliğinden kapanmaz, kararır (`WAKE_LOCK`, normal izin).
4. Ekranın güç tuşuyla kapanması yayını her Android sürümünde bitirir.
5. Kodlayıcı hatası yayını temiz bitirir; kendiliğinden yeniden deneme 3.7'de.

**Yapılacaklar.**
1. MediaCodec H.264 High / HEVC Main, Surface girişi. `KEY_LOW_LATENCY=1`, `KEY_PRIORITY=0`, `KEY_PREPEND_HEADER_TO_SYNC_FRAMES=1` (0.8 bulgu 72: ilk ikisi ölçülebilir etki yapmıyor, zararsız). Kare hızı sınırı `max-fps-to-encoder`
   **`setFloat`** ile (bulgu 69), isteğin 2 üstünde (60 için 62). `KEY_OPERATING_RATE=32767`; reddeden kodlayıcı bu anahtar olmadan bir kez daha açılır. I-frame aralığı 10 sn.
2. `EncoderConfig` (saf): ekran + istek + kodlayıcı sınırları → boyut ve anahtarlar; oran korunur, büyütme yok.
3. `ScreenEncoder`: sanal ekran + kodlayıcı, kare ve ayar alıcısı (`FrameSink`). Boyut değişince sanal ekran korunur (`resize` + `setSurface`), kodlayıcı yenilenir; API 34+ `onCapturedContentResize`, altında `DisplayListener`.
4. `requestKeyFrame()` duran ekranda da sonuç verir: tekrar kareler ~1,2 sn sonra durur (bulgu 71), kare gelmezse sanal ekran yeniden çizdirilir.
5. Kodlayıcı oturum açıldıktan sonra başlar. Saat `System.nanoTime()` (bulgu 68).

**Dosyalar.** `protocol-vectors/quic-control.json`, `quic/QuicControl.kt`, `Quic/QuicControl.swift`, `quic/EncoderConfig.kt`, `quic/ScreenEncoder.kt`, `quic/EncodeStats.kt`, `quic/CaptureService.kt`, `quic/CastPrompt.kt`, `src/debug/`,
`mobile/scripts/quic-device-test.sh castenc`.

**Testler (beklenen sonuç).** Birim: vektörler iki dilde; `EncoderConfig` boyut ve anahtarları; yenileme kararı; `EncodeStats` (0.8'den). Cihaz: 3 dk 1080p60 medyan ≤ 30 ms (0.8: 22), 60 fps, düşen kare yok; duran ekranda tam kare
≤ 200 ms; durandan harekete ilk kare ≤ 50 ms; 4 döndürmede birer yenileme, doğru boyut, akış ≤ 1 sn'de sürer; ekran zaman aşımından uzun bekleme; güç tuşu; HEVC 720p; sonunda ekran süresi eski hâlinde.

**Bitti ölçütü.** Encoder kararlı, anahtar kare isteğine duran ekranda da anında cevap veriyor.

*(Sonuç, 2027-01-01, Galaxy S24 Ultra (Android 17) ve Mac Debug, <campus Wi-Fi>: **geçti.** Birim: JVM 473 (2 atlanan = elle kanıt), Mac 490, bun 152, Rust vektörleri 14, `lint`, `tsc`, log gizliliği 143 dosya. Cihaz (`quic-device-test.sh castenc`):
3 dk 1080p60 medyan 14,5 ms, p99 35,2, 62 fps, düşen kare 0; duran ekranda tam kare 10/10, 75–103 ms; durandan harekete 15 deneme, medyan 21,7, en yavaş 30,6 ms; 4 döndürmede birer yenileme, 74–107 ms; 15 sn'lik ekran
süresinde 40 sn sonra ekran açık, süre geri kondu; güç tuşunda Mac "Stopped on your phone.", kodlayıcı, sanal ekran ve wake lock gitti; HEVC 720p medyan 11,4 ms. Son parça (HEVC) ayrı koşuda: ilk koşuda onay verilmedi. `cast` senaryosunun
otomatik yarısı da yeniden geçti.
**Yapılırken öğrenilenler:** (a) duran ekranda yüzeyi aynı anda alıp vermek bazen hiçbir şey çizdirmiyor (5 istekten 1'i cevapsız kaldı); araya 20 ms kondu, tam kare gelene kadar yineleniyor. (b) Kare sınırı tam 60 iken 60 Hz'de çalışan
ekranda karelerin %1–2'si atılıyordu; 62 ile binde 4–5'e indi, sıfırlanmadı (120 Hz'de 0). (c) `KEY_OPERATING_RATE=32767` üç turda, 120 ve 60 Hz'de her seferinde kazandı: durandan ilk kare ~35 yerine ~18 ms; 120 değerinin ölçülebilir etkisi yok.
**Denenmeyenler:** anahtarı reddeden bir kodlayıcı (S24 reddetmiyor), pil tüketimi (3 dk'da sıcaklık artışı iki ayarda da 0,9 °C), başka bir telefon.)*

### [x] 3.4 Framing ve akış kontrolü

**Amaç.** Kareleri QUIC akışlarıyla Mac'e taşımak; ağ yetişemeyince görüntünün giderek geride kalmasını önlemek. Pencere 3.6'da.
*(Ayrıntılandı ve üç noktada değişti, kullanıcı onaylı 2027-01-01.)*

**Kararlar.**
1. Mac'e ulaşmamış en eski kare 150 ms'yi geçerse aradaki kareler bırakılır, görüntü yeni bir tam kareyle sürer (eski ölçüt kare sayısıydı; süre 30 ve 60 fps'de aynı davranır).
2. Eksik karede Mac 100 ms bekler, sonra tam kare ister. Eksik kare o arada gelirse sırayla sürer, gelmezse ilk tam kareye atlar.
3. **Çıkarılanlar:** `ConfigChange` mesajı (her tam kare kendi boyutunu ve kodlayıcısını taşır), `Bitrate` mesajı (3.5'te kararı yalnız telefon verir), başlıktaki `session_id` (bağlantı başına tek oturum var).
4. Öncelik: oturum mesajları > kareler (eski kare önce) > dosya. Mac → telefon dosyanın ayarı 6.1'de.
5. Mac 2 sn boyunca yeni akış kabul etmezse yayın hata cümlesiyle biter (`NoCredit`), sessizce donmaz.

**Yapılacaklar.**
1. Biçim (vektörle sabit, `quic-control.json` `video` bölümü): kare başına uni akış `0x02` ‖ bayraklar u8 (bit 0 tam kare) ‖ `frame_no` u32 ‖ `pts_us` u64 ‖ uzunluk u32 ‖ tam karede kodlayıcı u8, genişlik u16, yükseklik u16 ‖ Annex-B verisi.
   Big-endian; veri ≤ 8 MiB. `pts_us` `System.nanoTime()` saatinden (0.8 bulgu 68). Kamera (5.2) aynı biçimi `0x03` ile kullanır. Oturum akışında yeni satır: `KEY` (Mac → telefon).
2. Rust `video.rs`: başlık + `DropPolicy` (saf). Atılan kare de numara alır. Atma başlayınca eski kareler `RESET` edilir; kuyruk boşalınca, en geç 500 ms'de bir tam kare istenir; tam kare hiç atılmaz. `client.rs`: kare başına görev, ulaştı bilgisi `stopped()`.
3. Kotlin `VideoSender` (`FrameSink`); `KeyFrameWanted` → `CastPrompt.requestKeyFrame()`. `EncodeMeter` yalnız debug'da yanında çalışır.
4. Mac `VideoStream` (başlık), `VideoReceiver` (sıra, boşluk, `KEY`; en çok 120 kare / 16 MiB), `QuicListener`'da ekran rolü (yalnız `cast` oturumunda), `QuicServer.onVideoFrame`.
5. **Stream kredisi (0.5 bulgusu, onaylı 2026-11-15).** Kare başına akış saatte 216 000 akış demektir ve Network.framework yeni kredi vermez; alıcı 1.6'daki `StreamCredit`'i kullanır. Gönderen `open_uni()` çağrısını 2 sn ile sınırlar.

**Dosyalar.** `protocol-vectors/quic-control.json`, `quic-core/src/video.rs`, `client.rs`, `jni_api.rs`, `quic/VideoSender.kt`, `QuicCore.kt`, `QuicManager.kt`, `CastPrompt.kt`, Mac `Quic/VideoStream.swift`, `Quic/VideoReceiver.swift`, `Quic/QuicListener.swift`,
`mobile/scripts/quic-device-test.sh castvideo`.

**Testler (beklenen sonuç).** Vektörler Rust ve Swift'te. Birim: atma kuralı; sıraya koyma (sırasız, eksik, geç, yarım, art arda boyut değişimi). Rust: test içi UDP aktarıcıyla 2 sn band boğma ve %2 kayıp → teslim edilen karenin yaşı sınırlı, band açılınca ≤ 1 sn'de
görüntü sürer; kredi vermeyen sunucu → `NoCredit`. Gerçek Mac alıcısı + Rust istemcisi: 12 000 kare takılmadan, sırayla. Cihaz (tek onay, ~2 dk; kısaltıldı, kullanıcı onaylı 2027-01-01): 1 dk hareketli ekranda eksik kare ≤ %1; duran ekranda 3 tam kare isteği ≤ 500 ms (ikisi de ölçümden sonra gerçek ağa göre değiştirildi, kullanıcı onaylı: önce 0 ve 300 ms idi);
yatay ve geri döndürme ≤ 1 sn; 10 sn'lik kayıt hatasız çözülür; Mac'ten temiz durdurma. 3 dk'lık ölçüm, 10 tam kare isteği, 4 döndürme, yayın sırasında telefondan 300 MB dosya (`castvideo`, `VIDEO_FULL=1`), uçtan uca gecikme ve gerçek ağda kayıp 3.10'da.

**Bitti ölçütü.** Frame taşıma ve düşürme politikası testli; keyframe isteği çalışıyor.

*(Sonuç, 2027-01-01, Galaxy S24 Ultra (Android 17) ve Mac Debug, <campus Wi-Fi>, telefon 2,4 GHz'de: **geçti (değişen ölçütle).** Birim: Rust 159, JVM 476 (2 atlanan), Mac 506, bun 153, `lint`, `tsc`, clippy, log gizliliği; Release Mac ikilisinde
deneme parçası yok. Gerçek Mac alıcısı: 12 000 kare eksiksiz, sırayla; yarıda kesilen kare gösterilmedi, `KEY` istendi. Test içi aktarıcı: 2 sn 1 Mbit/sn'de 2 kare geç (kural kapalıyken 109 kare, 1,9 sn), band açılınca < 0,1 sn; %2 kayıpta 360/360, en uzun
duruş 36 ms. Cihaz (`quic-device-test.sh castvideo`): 1 dk'da 3711 kare geldi, 17 eksik (%0,5); en düşük gecikmenin üstünde medyan 16, p95 92, p99 126, en çok 232 ms; tam kare isteği 186, 386, 353 ms; döndürme 199 ve 205 ms; kayıt 624/624 kare hatasız.
**Öğrenilenler:** (a) Ağ kendisi duraklıyordu: modeme ping Mac'ten 151, telefondan 111 ms'ye çıktı; 150 ms kuralı dakikada 11 kez çalıştı. (b) Her seferinde bırakılan 10–15 karenin çoğu aslında Mac'e varmıştı, yalnız onayı gecikmişti. (c) Bitrate sabit
(12 Mbit/sn): daha yavaş ağda görüntü sık atlar, 3.5'in işi. **Bakılmayanlar:** en uzun duruşun süresi, telefon Wi-Fi'ının yayın sırasında uykuya geçip geçmediği (ikisi 3.5'te).)*

### [x] 3.5 Adaptif bitrate ve elle ayarlar

**Amaç.** Yavaş ya da duraklayan ağda (2,4 GHz dahil) görüntünün düzgün sürmesi: kalite ağa uyar, kullanıcı isterse Mac'ten seçer.
*(Genişletildi ve ayrıntılandı, kullanıcı onaylı 2027-01-01.)*

**Kararlar.**
1. Otomatik (varsayılan), sırayla: 1080p60 12 → 5 Mbit/sn, 1080p30 5 → 3, 720p30 3 → 0,6 (alt sınır 1'den indirildi, kullanıcı onaylı 2027-01-01: 1 Mbit/sn'lik hatta eksik kare %49'dan 0'a indi). Düşüş hızlı, çıkış yavaş; tutmayan çıkıştan sonra sonraki deneme gecikir. 0,6 Mbit/sn'nin altında görüntü atlayarak sürer.
2. Elle: Mac Settings ▸ **Screen**: *Adapt to the network* (açık), *Resolution* (1080p / 720p), *Frame rate* (60 / 30), *Quality* (High / Medium / Low). Uyum açıkken üst sınır, kapalıyken sabit değer. Yayın sürerken hemen uygulanır. Faz 3 bitene kadar yalnız debug.
3. Denetleyici Kotlin yerine Rust'ta (karelerin varış süresi orada; gerçek, daraltılmış bir bağlantıda telefonsuz denenir). Mac yalnız isteği bildirir, kararı gönderen verir.
4. 3.4'teki 150 ms sınırı ölçülerek 150–250 ms arasında yeniden seçilir.
5. Telefonun Wi-Fi kilidi (`WIFI_MODE_FULL_LOW_LATENCY`) denenir, ölçülebilir yararı yoksa eklenmez (belge: yalnız uygulama öndeyken etkin).

**Yapılacaklar.**
1. `q.req`'e isteğe bağlı `max_kbps`, `adapt`; oturum akışında `WISH {…}` satırı (Mac → telefon). Bozuk ya da eksik alan varsayılan.
2. Rust `rate.rs` (saf) `RateController`: 500 ms'de bir, karelerin ortanca varış süresi, sakin seviye, üretilen ve ulaşan bayt → bitrate + basamak. Dar hat ile duraklayan hat ayrılır (Faz 0 `DelayRateController` dersi). `EncodeAs { kbps, fps, max_res }` olayı.
3. Kotlin: yalnız bitrate değiştiyse `PARAMETER_KEY_VIDEO_BITRATE`, değilse yeni kodlayıcı. Mac: `VideoWish`, `CastSettings`, Settings sekmesi.
4. Debug: `examples/narrow_link.rs` (Mac'te telefonla alıcı arasında hat daraltıcı), ölçerlere en uzun duruş ve basamak.

**Dosyalar.** `protocol-vectors/quic-control.json`, `quic-core/src/rate.rs`, `client.rs`, `video.rs`, `jni_api.rs`, `quic/QuicControl.kt`, `QuicManager.kt`, `ScreenEncoder.kt`, `EncoderConfig.kt`, Mac `Quic/QuicControl.swift`, `Quic/CastSettings.swift`, `SettingsWindow.swift`.

**Testler (beklenen sonuç).** Telefonsuz, gerçek gönderme çekirdeği daraltılmış bağlantıda: 3 Mbit/sn → ≤ 5 sn'de uyar, sonra eksik kare ≤ %2, en uzun duruş ≤ 0,5 sn; 1 Mbit/sn → 720p30, en uzun duruş ≤ 1 sn; açılınca ≤ 60 sn'de 1080p60, gidip gelme yok;
dakikada 10 kez 100–200 ms duraklayan hatta bitrate ≥ 8 Mbit/sn; uyum kapalıyken seçilen değer korunur. Birim + vektörler. Cihaz (`castadapt`, tek onay, ~5 dk): bu ağda 1 dk eksik ≤ %1, duruş ≤ 0,5 sn; hat 3 ve 1 Mbit/sn'ye daraltılıp açılınca basamak iner ve çıkar;
yayın sırasında 720p30 seçimi ≤ 1 sn; Wi-Fi kilidi açık/kapalı 10'ar tam kare isteği.

**Bitti ölçütü.** Kalite ağa uyum sağlıyor, testli ve sınırlı; elle ayar çalışıyor.

*(Sonuç, 2027-01-02, Galaxy S24 Ultra (Android 17) ve Mac Debug, <campus Wi-Fi>: **geçti.** Birim: Rust 182, JVM 480 (2 atlanan), Mac 511, bun 153, `lint`, `tsc`, clippy, log gizliliği; Release'te deneme parçası yok. Telefonsuz ağlar (`tests/rate.rs`, 10'ar koşu, hepsi geçti): 3 Mbit/sn eksik
≤ %0,3 (sabit 12 Mbit/sn'de ~%93), duruş ≤ 0,35 sn; 1 Mbit/sn 720p30, eksik ≤ %6,6, duruş ≤ 0,34 sn; açılınca 23–30 sn'de 1080p60; duraklayan ve yoğun (kalibre 2,4 GHz) hatta 12 Mbit/sn korunur, eksik ≤ %0,6.
Cihaz (`castadapt`, kaydırılan sayfa, telefon 5 GHz'de): olduğu gibi 1868 karede 0 eksik; yoğun 2,4 GHz taklidi 4 eksik / 2794, duruş 194 ms, tam kalite; 3 Mbit/sn %2,2 eksik, duruş 586 ms; 1 Mbit/sn %1,1 eksik, 215 ms; 720p30 seçimi 358 ms.
Açılınca dönüş bu koşuda 61 sn'ydi (sınır 60); nedeni düzeltildi ve yeni hâl telefonda yakalamasız doğrulandı (`SYNTH_NARROW=1 videosynth`, iki koşu: 34 ve 41 sn). Yakalamalı koşu son kodla yinelenmedi.
**Öğrenilenler:** (a) İlk cihaz koşusu (2027-01-01) kötüydü, betiğin sınırları geçtiği hâlde: kalite 720p'ye düştü, 3 Mbit'te %63 eksik. Nedenler: küçük karelerin Wi-Fi gecikmesi darlık sanıldı; ilk tam kare 14 KB'lık başlangıç penceresiyle saniyeler sürdü (artık 256 KB); tam kare ötekilerin
~12 katı, geç kalınca yenisi isteniyor ve döngüye giriyordu (artık 800 ms tanınır); 25 ms bekletilen onaylar kuyruk sanıldı. Masadaki ağ bunları ancak tam kare boyu ve gecikme gerçeğe göre ayarlanınca gösterdi. (b) Geç sayma sınırı 250 ms seçildi (150 / 200 / 250 yan yana).
(c) Wi-Fi kilidi etkisiz (kilitli ve kilitsiz ortalama 279 ms), eklenmedi. (d) Gürültü deseni ~3 Mbit/sn'nin altına sıkışmıyor; düşük hızda kaydırılan sayfayla ölçülür.
**Bakılmayanlar:** son kodla gerçek bir 2,4 GHz ağ (telefon 5 GHz'deydi; 3.10'da); Settings sekmesi yalnız çizilmiş resminden görüldü.)*

### [x] 3.6 Mac decoder ve pencere

**Amaç.** Telefonun ekranını Mac'te düşük gecikmeyle canlı göstermek. Yalnız izleme: pencereden telefonu yönetmek kapsam dışı.
*(Ayrıntılandı, kullanıcı onaylı 2027-01-02.)*

**Kararlar.**
1. Çerçevesiz, köşeleri yuvarlak pencere (kullanıcı seçimi); ilk kare gelince, telefonun oranında, ekranın en çok %80'i yükseklikte açılır. Boyutunu ve yerini hatırlar, resmin her yerinden sürüklenir.
2. Pencereyi kapatmak paylaşımı durdurur. Paylaşım başka nedenle biterse son görüntü kararır, neden yazılır; birkaç saniye sonra ya da tıklayınca kapanır.
3. Telefon dönünce pencere de döner: aynı büyüklük ve merkez, ekrana sığmazsa küçülür.
4. Üst çubuk yalnız fare üstündeyken, resmin üstüne biner: kapat / küçült / tam ekran, telefonun adı, **hep üstte tut**, **görüntüyü kopyala** (⌘C). Esc tam ekrandan çıkar. Kopyalanan görüntü telefona geri gönderilmez (`PasteboardWatcher.writeImage`).
5. HEVC: çözme süresi H.264'ten en çok 3 ms uzunsa ve hata yoksa varsayılan olur (yalnız donanım çözücü varsa), yoksa H.264 kalır.
6. "Cast Screen" kutusu ve pencere Faz 3 bitene kadar yalnız debug.
7. *(Eklendi, kullanıcı onaylı 2027-01-02.)* Kareler geldiği an değil, **eşit aralıkla** gösterilir: kullanıcı denemesinde görüntü takılmadı ama akıcı da gelmedi (57–59 kare/sn geliyordu, Mac ekranı 60 Hz). Bekletme ağın o anki dalgalanmasına göre ayarlanır ve sınırlıdır; yavaş ya da duraklayan ağda gecikme birikmez.

**Yapılacaklar.**
1. `VideoUnits` (saf): Annex-B → parametre setleri + AVCC/HVCC, `CMVideoFormatDescription`, `CMSampleBuffer` (`DisplayImmediately`).
2. `CastPicture`: `AVSampleBufferDisplayLayer` + `sampleBufferRenderer`, ana iş parçacığı dışında. Çözme hatası, `requiresFlush` ya da hazır olmama → `flush` ve `askForKeyFrame()`. `QuicServer.onVideoFrame`'e bağlanır.
3. `CastGeometry` (saf): ilk boyut, dönme, sığdırma. `CastWindow`: pencere, üst çubuk, bitiş görünümü.
4. `FramePacer` (saf): karenin telefondaki zamanından ve Mac ekranının yenilenme anlarından gösterim anını hesaplar; katman kareyi o anda gösterir. Önce/sonra karşılaştırması: aynı karenin iki kez göründüğü ve hiç görünmeyen kare sayısı.
5. Gerekirse sonra `VTDecompressionSession` + Metal. Debug: `VideoDecodeMeter` çözme süresini ölçer.

**Dosyalar.** Mac `Quic/VideoUnits.swift`, `Quic/CastPicture.swift`, `Quic/CastGeometry.swift`, `Quic/CastWindow.swift`, `Quic/CastController.swift`, `Quic/CastSettings.swift`, `Quic/VideoDecodeMeter.swift`, `mobile/scripts/quic-device-test.sh castwindow`.

**Testler (beklenen sonuç).** Birim: testin macOS kodlayıcısıyla ürettiği gerçek H.264 ve HEVC dönüştürülür, boyutu okunur, çözülür; bozuk veri çökertmez; geometri (dikey, yatay, küçük ekran, dönüp gelme); çözme hatasından sonra tam kare istenir ve sürer.
Görünümün resmi telefon denemesinden önce kullanıcıya gönderilir. Cihaz (tek onay): kaydırılan sayfa 1080p60 ≥ 59 kare/sn, çözme hatası 0; H.264 ve HEVC çözme süresi; döndürme ≤ 1 sn; çözücü bozulunca ≤ 1 sn'de toparlanma; işlemci ≤ tek çekirdeğin %25'i;
ardından kullanıcı pencereyi dener (boyut, tam ekran, döndürme, hep üstte, kopyalama, kapatma). Uçtan uca gecikme 3.10'da.

**Bitti ölçütü.** Mac'te telefon ekranı akıcı görünüyor; pencere davranışı doğru.

*(Ara sonuç, 2027-01-02, Galaxy S24 Ultra, Mac Debug, mevcut Wi-Fi ağı. Cihaz `castwindow`, tek onay: kaydırılan sayfa 1080p60 **61,8** (H.264, 1 eksik / 1241) ve **62,0** kare/sn (HEVC, 0 / 1247); pencerede 3980 karede çözme hatası 0
(tek hata bilerek bozulan kare); çözme süresi ortanca / p95: HEVC **1,9 / 2,5 ms**, H.264 **2,4 / 3,6 ms** → 5. karara göre **varsayılan HEVC** (Mac donanımla çözebiliyorsa; yedeği H.264). Döndürme 810 ve 699 ms; bozulan çözücü 69 ms'de toparlandı;
işlemci tek çekirdeğin %15'i; pencere kapanınca paylaşım ve kodlayıcı durdu. Betik ilk koşuda H.264 için 450 hata yazdı: `VideoDecodeMeter` akışın ortasında başlıyordu. Aynı oturumda tam kareyle başlatılınca 746 karede 0; ölçüm aracı artık tam kareyi bekliyor.
Telefonsuz denemede çıkıp düzeltilenler: pencere her döndürmede yarım nokta kayıyordu (artık kullanıcının bıraktığı yer saklanır), kenardaki pencere dönüp gelince eski yerine dönmüyordu, bitişten hemen sonraki yeni paylaşım kararmış başlıyordu,
üst çubuk görünmez başlık çubuğunun altında kalıyordu.)*
*(Kullanıcı denemesi, 2027-01-02: boyut, tam ekran, döndürme, hep üstte, kopyalama ve kapatma çalıştı; görüntü takılmadı ama **akıcı gelmedi** → 7. karar. Neden ekranda sayıldı (numaralı kareler, ölçülen gecikmelerin taklidi):
geldiği an gösterilince saniyede 14,5 kare hiç görünmüyordu, `FramePacer` ile 1,3; ek gecikme ≈ 14 ms. Duraklayan 2,4 GHz taklidinde 19 → 4 (son ayardan önce). Gösterim payı (12 ms) üç ayarın sırası değiştirilerek üçer kez ölçülmesiyle seçildi.
Ekran yakalama bazı koşularda yalnız 30 resim/sn verdi; sıradan bir katman da yarım göründüğü için o koşular sayılmadı.)*
*(Sonuç, 2027-01-02: **geçti, 3.6 kapandı.** `castpace`, telefonun hotspot'u (5 GHz), tek onay: 62,0 kare/sn, 0 eksik; hiç görünmeyen kare saniyede **10,7 → 2,0** (kalan 2, telefonun 62, Mac ekranının 60 olmasından; 62 sınırının nedeni 3.3'te), ek gecikme 17 ms.
Kullanıcı eski ve yeni hâli arka arkaya gördü: **yeni hâli akıcı.** Birim: 537 Mac testi; Release'te deneme metni yok; log gizliliği temiz. Uçtan uca gecikme 3.10'da ölçülür.)*

### [x] 3.7 Dayanıklılık: döndürme, tek uygulama, FLAG_SECURE

**Amaç.** Telefonda tüm ekran yerine tek bir uygulamanın paylaşılabilmesi; korumalı (siyah) ekranların hata sanılmaması; kodlayıcı hatasından kendiliğinden toparlanma; bitiş nedeninin doğru yazılması.
*(Ayrıntılandı, kullanıcı onaylı 2027-01-02.)* Döndürme 3.3–3.6'da yapıldı; burada yalnız bozulmadığına bakılır.

**Kararlar.**
1. Onay penceresi iki seçeneği de sunar; hangisinin önden geldiğini telefon belirler. Seçim telefonda yapılır, Mac'e yeni ayar eklenmez. *(Değişti, kullanıcı kararı 2027-01-02: "önden tüm ekran" şartı kalktı. One UI'ın penceresi "tek uygulama"yı her zaman öne koyuyor ve `setInitiallySelectedSource`'u okumuyor; kullanıcı zaten seçebildiği için önemli değil.)*
2. Paylaşılan uygulamadan çıkınca paylaşım sürer; Mac'te son görüntü kararır ve "The app you share is not on your phone's screen." yazar, dönünce görüntü geri gelir.
3. Resim ≈ 2 sn simsiyah kalırsa pencerenin altında "Nothing to see? Some apps, such as banking apps, hide their screen." çıkar, görüntü gelince kaybolur.
4. Kodlayıcı hata verirse telefon onu kendiliğinden yeniden kurar: 30 saniyede en çok 3 kez, sonra paylaşım biter. Yeni onay gerekmez.
5. Yeni bitiş cümleleri: "Your phone's screen went off.", "Your phone could not go on sharing its screen."; öbür durumlarda bugünkü.
6. Telefon Mac'e hangi uygulamanın paylaşıldığını söylemez.

**Yapılacaklar.**
1. Telefon: `CastConsentActivity` (iki kaynak, `createConfigForUserChoice`), `CaptureService` (görünürlük, bitiş nedeni), `CastPrompt` (oturum satırı, mevcut `sendSessionLine`), `ScreenEncoder` + `EncoderRetry` (saf), `EncoderPlan` en küçük boyut.
2. Ortak satır `STATE {…}` (telefon → Mac, oturum stream'i): `visible` (bool), `end` (`screen_off` | `failed`, `END`'den hemen önce); hepsi isteğe bağlı, tanınmayan yok sayılır. Vektörler: `cast_state`.
3. Mac: satırın okunması, `CastStatus` cümleleri, `CastWindow` (uygulama ekranda değil görünümü, ipucu), `BlackPicture` (saf: noktaların ≥ %99,5'i siyah; sistem çubukları sayılmaz). Resim önce gösterim katmanından okunur; olmazsa 10 saniyede bir gelen küçük tam kareler çözülür.
4. Debug: `MotionActivity --es secure on`, kodlayıcıyı düşüren komut, `quic-device-test.sh castapp`.

**Testler (beklenen sonuç).** Birim: vektörler iki dilde, `EncoderRetry`, `EncoderPlan` küçük/bölünmüş pencere, `BlackPicture`, `CastStatus`. Görünümlerin resmi telefon denemesinden önce kullanıcıya gönderilir.
Cihaz (2 onay, ~5 dk): **tek uygulama** → Mac yalnız onu gösterir; döndürme ≤ 1 sn; ana ekrana çıkınca ≤ 1 sn'de "ekranda değil", dönünce ≤ 1 sn'de görüntü; uygulama kapanınca iki uç temiz (davranış kaydedilir).
**Tüm ekran** → korumalı sayfa siyah, ipucu ≤ 4 sn (yedek yolda ≤ 12), çökme yok; düşürülen kodlayıcı ≤ 2 sn'de döner; güç tuşu → paylaşım biter, neden doğru.

**Bitti ölçütü.** Pipeline ekran değişimlerine dayanıklı.

*(Sonuç, 2027-01-02, Galaxy S24 Ultra, Android 17, ofis Wi-Fi'ı, `castapp`, 2 onay: **tek uygulama** çalışıyor (1080x2340 HEVC, 0 eksik); döndürme 712 ve 692 ms; uygulamadan çıkınca Mac 246 ms'de söyledi, paylaşım sürdü, dönüşte 237 ms ve görüntü geldi;
uygulama kapatılınca **Android paylaşımı kendisi bitiriyor** (≈ 0,9 sn), iki uç temiz. **Tüm ekran:** korumalı sayfada ipucu 2,5 sn'de çıktı, sayfa açılınca 0,5 sn'de kayboldu; ekran kapanınca Mac "Your phone's screen went off." yazdı.
Bulgular: (a) bağlantı hemen kapanınca son satır yolda kayboluyordu; telefon nedeni yazıp 200 ms sonra bitiriyor. (b) One UI onay penceresi "tek uygulama"yı hep öne koyuyor → 1. karar değişti. (c) Gösterim katmanı görünen resmi yayın sürerken de veriyor ama Apple garanti etmiyor; vermezse
küçük tam kareler çözülür, ekran duruyorsa bir kez tam kare istenir. İlk telefonsuz denemede ipucu bir kez hiç çıkmadı, sonraki 15'ten fazla denemede ve telefonda çıktı; nedeni bulunamadı. (d) Yeni derlenen Debug Mac uygulamasında Anahtar Zinciri penceresi 5 saniyeden uzun açık kalırsa telefon bağlantıdan vazgeçiyor.
**Telefonda ölçülmeyen, kullanıcı kararıyla 3.10'a taşınan iki madde** (son koşudan sonra iletişimi etkileyen değişiklik yok): düşürülen kodlayıcının ≤ 2 sn'de dönmesi (betiğin ilk komutu onu hatasız susturuyordu, komut düzeltildi; sayım kuralı birim testli) ve tek uygulama paylaşılırken
bildirim panelinin Mac'te görünmemesi. İkisi de `CAST_PART=rest quic-device-test.sh castapp`, tek onay, ~40 sn.)*

### [x] 3.8 Doze ve ekran kapalı başlatma

**Amaç.** Mac'teki ekran isteğinin, uzun süredir dokunulmamış ve uyuyan telefona ulaştığını ölçmek. Ağırlıklı olarak ölçüm aşaması; kod ancak ölçüm gerektirirse değişir.
*(Ayrıntılandı, kullanıcı onaylı 2027-01-02.)* FCM push-wake ön koşul değil; One UI'ın servisi öldürmesi (#29–#31) ayrı bir güvenilirlik işi.

**Kararlar.**
1. Önce ölçülür; istek her durumda ≤ 5 sn'de ulaşıyorsa kod değişmez.
2. LAN kopmuş ama telefon relay'deyse (ölçüm gösterirse) Mac vazgeçmez: `stat.lan` ipucunu relay'den yollar, "Reaching your phone…" yazar, LAN'ı en çok 15 sn bekler; gelirse ister, gelmezse bugünkü cümle. Görüntü yine yalnız LAN'dan.
3. Pil muafiyeti kapalıyken ulaşmaması hata sayılmaz, belgelenir.
4. Muafiyet ayarı yalnız deneme uygulamasında kapatılıp açılır, sonda eski hâline döner.

**Yapılacaklar.**
1. `quic-device-test.sh castsleep` (kabloyla, taklit): ekran kapalı, hafif ve derin Doze (`battery unplug`, `deviceidle force-idle`), muafiyet açık ve kapalı; bildirimin çıkma süresi. Betik ayarları her durumda geri alır.
2. `quic-device-test.sh castnight` (kablosuz, gerçek): 10, 20 ve 35. dakikada birer istek; süreler telefonun log'undan, iki saatin farkı düzeltilerek.
3. Yalnız 2. karar gerekirse Mac: `QuicService.startCast`, `CastStatus.reaching`, saf bekleme kuralı ve testleri.

**Testler (beklenen sonuç).** Ekran kapalı, taklit hafif ve derin uyku (muafiyet açık): bildirim ≤ 5 sn. Muafiyet kapalı: sonuç kaydedilir. Gerçek 10 / 20 / 35. dakika (muafiyet açık): her biri ≤ 5 sn (2. karar devreye girerse ≤ 20 sn).

**Bitti ölçütü.** Davranış ölçüldü ve belgelendi.

*(Ara sonuç, 2027-01-02, Galaxy S24 Ultra, Android 17, ofis Wi-Fi'ı. **Kabloyla, taklit** (`castsleep`): ekran kapalı 355 ms, hafif uyku 480 ms, derin uyku 226 ms, iki dakikadır derin uyku 340 ms, aynısı pil muafiyeti **kapalıyken** 227 ms. LAN bağlantısı hiç kopmadı, 2. karara gerek kalmadı.
**Kablosuz, gerçek** (`castnight`): 10. dakikada telefon hafif uykudaydı (17.25'ten beri), bildirim 631 ms'de geldi. 20. ve 35. dakikada 157 ve 146 ms, ama telefonun kilidi 17.32'de açılmıştı ve bir daha uyumadı: bu ikisi **uykuyu ölçmez**. Betik bunu görmüyordu, artık her istekte Android'in uyku kaydını da yazıyor.
Ölçülmeyen: saatlerce dokunulmamış, kablosuz telefon.)*
*(Sonuç, 2027-01-02: **3.8 kapandı, kullanıcı kararıyla.** Uygulama kodu değişmedi (1. karar). Uzun gerçek uyku için ayrı test yapılmayacak: en kötü sonuç ilk isteğin ulaşmaması, veri kaybı beklenmez. Özellik günlük uygulamaya gelince bir sabah telefona dokunmadan bir kez denenecek; bildirim gelmezse 2. karar uygulanır.)*

### [x] 3.9 Dokümantasyon güncellemesi (Faz 3)

**Yapılacaklar.** `mobile/CLAUDE.md` (CaptureService, ScreenEncoder, VideoSender, BitrateController), `mac/CLAUDE.md` (`Quic/Video*`, `CastWindow`, Cast karosu), kök `CLAUDE.md`, `TECHNICAL.md` (video başlığı, oturum stream'i), `protocol-vectors/README.md`, `RoadMap.md` ("Mirror your Android screen to Mac" maddesi).

**Testler (beklenen sonuç).** Atıflar gerçek; RoadMap maddesi durumu yansıtıyor.

**Bitti ölçütü.** Dokümanlar kodla uyumlu.

*(Sonuç, 2027-01-02: **geçti.** `TECHNICAL.md`'de ekran kendi bölümünde (§5.7: istek ve onay, oturum satırlarının tablosu, görüntünün yolu, kalite, pencere, tek uygulama, uyuyan telefon); §5.6'dan taşınan hiçbir ölçüm kaybolmadı. Faz 3'ün 29 uygulama dosyası hem bir `CLAUDE.md`'de hem `TECHNICAL.md` haritasında.
Kök `CLAUDE.md`'ye iki uygulamayı bağlayan kurallar, `mobile/CLAUDE.md`'ye deneme senaryolarının tablosu eklendi; eskimiş bir cümle düzeltildi (kodlayıcı hatası artık paylaşımı hemen bitirmiyor). `README.md` yayına kadar değişmez. Açılış listesi 3.10'un sonunda. Kod değişmedi, testler 3.10'da koşulur.)*

### [x] 3.10 Faz 3 genel testi

*(Ayrıntılandı, kullanıcı onaylı 2027-01-02.)* Önceki aşamalarda geçen maddeler tekrarlanmaz: korumalı ekran (3.7), yavaş ağda kalite (3.5), uyuyan telefon (3.8).

**Kararlar.**
1. Uçtan uca gecikme kamerayla değil **saatle** ölçülür: karenin telefonda çizildiği an (`pts`) ile Mac'in onu gösterdiği yenilenme anı, iki saatin farkı (adb) çıkarılarak. Panellerin yanma süresi dahil değil. Sınır: ortanca ≤ 120 ms.
2. Uzun deneme "tek uygulama" onayıyla koşulur; 3.7'den kalan iki madde de aynı onaya sığar.
3. Uzun yayında desen yerine kaydırılan sayfa.
4. Gerçek 2,4 GHz denemesi kalır (telefonun hotspot'u 2,4 GHz'e alınarak).

**Yapılacaklar (yalnız deneme araçları).** Gecikme ölçümü (`PaceMeter`, `cast-latency`, telefonda saat satırı); `castfinal` (her şey tek onayda, `narrow_link` üzerinden); `castreal` (gerçek ağ, 60 sn, tek onay); `castvideo` ve `castadapt` HEVC'yi de kabul eder.

**Beklenen sonuç.**
- **Telefonsuz:** tüm bileşen testleri, `quic-it.sh`, lint, `tsc`, log gizliliği; iki Release sürümünde deneme parçası yok.
- **`castfinal`** (1 onay, ~10 dk): bildirim paneli Mac'te görünmez; düşürülen kodlayıcı ≤ 2 sn'de döner; 3 dk 1080p60 eksik ≤ %1, duruş ≤ 0,5 sn; gecikme ortanca ≤ 120 ms; 10 tam kare isteği ≤ 0,5 sn; 4 döndürme ≤ 1 sn; yayın sürerken 300 MB dosya sağlam ve ≥ 30 kare/sn; %2 kayıpta duruş ≤ 1 sn.
- **Regresyon:** pano iki yönde, pano resmi, bildirim, pil, Mac → telefon dosya.
- **`castreal`, gerçek 2,4 GHz** (1 onay, ~2 dk): kopmaz, duruş ≤ 1 sn, eksik ≤ %5.
Hedefe ulaşılamazsa hedef 1080p 30 fps / 720p'ye iner; bu değişiklik kullanıcı onayıyla plana yazılır.

*(Sonuç, 2027-01-02: **Faz 3 kullanıcı kararıyla kapandı.** **Telefonsuz kısım geçti:** Mac 547, telefon JVM 484 (2 atlanan), Rust 182, bun 154, lint, `tsc`, clippy, log gizliliği 145 dosya; Mac Release'te 18 deneme metninden 0, telefonun release modülünde deneme sınıfı 0; telefonun QUIC kütüphanesi kaynağıyla birebir aynı.
**Telefonlu kısım (`castfinal`, regresyon, `castreal`) koşulmadı:** kullanıcı "bu testleri zaten defalarca yaptık, günlük kullanımda sorun yaşarsam bildiririm" dedi. Parçaların çoğu kendi aşamasında telefonda geçti. **Telefonda hiç ölçülmeyenler:** uçtan uca gecikme, 3 dk kesintisiz yayın ve yanında dosya, %2 kayıp, düşürülen kodlayıcının dönüşü,
tek uygulamada bildirim paneli, uyumlu hâliyle gerçek 2,4 GHz, Faz 3 sonrası pano / bildirim regresyonu. Senaryolar hazır; biri sorun çıkarırsa oradan başlanır. Yan bulgu: saat karşılaştırması 24 ms şaşıyordu, düzeltildi (3.8'in süreleri o kadar uzar, sonuç aynı).)*

**Açılış listesi (3.9'da çıkarıldı).** *(Yapıldı, 2027-01-02, kullanıcı kararı: özellik 0.14.0-beta.3 ön sürümüyle açılır. 1, 2, 4 ve 5 `release/v0.14.0-beta.3` dalında; `README.md` kararlı sürümü anlattığı için tam anlatım 0.14.0 ile gelir. 3 yayınla, 6 yayından sonra. Kullanıcı iki yayın derlemesini 2027-01-02'de kurdu, denedi ve yayınlanmasını istedi.)* Özelliği deneme sürümünden herkese açmak için değişecek yerler:
1. Mac: `CastController.isAvailable` (karo, Ayarlar ▸ Screen ve `QuicService`'teki `askedKinds` buna bağlı).
2. Telefon: `ClipForegroundService.quic()` içindeki `consentKinds` (bugün yalnız `debuggable`).
3. İki uygulama birlikte çıkar: eski telefon uygulaması `unsupported` döner, Mac "Update Link to Mac on your phone" der.
4. Dokümanlar: `README.md` (özellik tablosu, kullanım, gizlilik, "roadmap" cümlesi), `RoadMap.md` maddesi `[x]`, `TECHNICAL.md` §5.7 durum notu, `CLAUDE.md` dosyalarındaki "debug builds only" cümleleri, sürüm notu.
5. Release denetimi: `mac/scripts/quic-it.sh --release` işaretleri (`[CastTest]`, `cast-…`) Release'te yine 0 olmalı; telefonda `EncodeMeter` yalnız debug kalır.
6. Yayından sonra: kullanıcı bir sabah telefona dokunmadan "Cast Screen"e bir kez basar (3.8).

---

## [ ] Faz 4 — Android ses çıkışını Mac'e yönlendirme

Ses MediaProjection oturumu üzerinden yakalanır; ekran yansıtma açıksa aynı onay ve aynı QUIC oturumu kullanılır. Yalnız LAN-direct;
oturum `q.req {kind:"audio"}` ile açılır. Büyüklük: **M**. Bağımlılık: Faz 3 (MediaProjection oturum yönetimi). Faz 0 kapıları değerlendirildi (0.12): "Mac'te DATAGRAM" **geçti** (ses yolu 4.4), "stream/sn ~110" telefonda **kaldı** (4.5 silindi), "popüler uygulamalar ses yakalamaya izin veriyor" **3/4 geçti, Spotify yakalanamıyor** (4.9). **4.4 uygulanır; 4.6 yalnız 4.4'ün ses + video birlikte yük testi kalırsa.**

### [ ] 4.1 Ses taşıma soyutlaması ve seçim

**Amaç.** Ses paketini taşıyan yolu, çekirdek mantığı değiştirmeden değiştirilebilir kılmak.

**Yapılacaklar.**
1. Taşıma arayüzü (Rust çekirdeği ve Swift tarafı): `send(packet)`, `recv() -> packet`, `close()`; paket başlığı `channel_id (1 B) · seq (2 B) · timestamp_us (4 B)` + Opus yükü (~350 bayt; MTU sorunu yok). `timestamp_us` **monotonik saatten** gelir (`System.nanoTime()`, 0.8 bulgu 68).
2. Seçim sırası (Faz 0 kapıları değerlendirildi, 0.12): **QUIC DATAGRAM** (varsayılan) → **ayrı UDP soketi** (yalnız 4.4'ün ses + video yük testi kalırsa). Kısa uni stream yolu plandan çıktı: ~110 stream/sn telefonda kaldı (p99 video 30,5 ms, ses 34,4 ms; eşik 20 ms).
3. Seçilen yol `q.offer` içinde isteğe bağlı `audio` alanıyla bildirilir (`{"t":"dgram"|"udp","port"?,"key"?}`); alan vektörle sabitlenir, eski peer yok sayar.
4. Ses yolu anahtar/port bilgisi asla loglanmaz.

**Dosyalar.** `quic-core/src/audio_transport.rs`, `Quic/AudioTransport.swift`, `protocol-vectors/quic-control.json` (ses başlığı ve `q.offer.audio`).

**Testler (beklenen sonuç).** Vektör: ses paketi başlığı ve `q.offer.audio` biçimi Swift/Kotlin/Rust'ta aynı; geçersiz `t` reddedilir. Birim: arayüze sahte bir taşıma takılır, sıra dışı/kayıp paket üretir, çekirdek mantığı bunlarla çalışır.

**Bitti ölçütü.** Ses mantığı taşımadan bağımsız ve vektörle sabit.

### [ ] 4.2 Android yakalama (AudioPlaybackCapture)

**Yapılacaklar.**
1. `AudioPlaybackCaptureConfiguration`: `USAGE_MEDIA`, `USAGE_GAME`, `USAGE_UNKNOWN`; 48 kHz stereo PCM16; `RECORD_AUDIO` izni (çalışma zamanında, lazily, SMS gönderme izni kalıbıyla; `blocked` durumu açıklaması dahil).
2. Ekran yansıtma aktifse **aynı** `MediaProjection` örneği kullanılır; ikinci onay istenmez. Yalnız ses istense bile Android ekran paylaşımı onay penceresini gösterir (AudioPlaybackCapture bir MediaProjection ister): bildirim metni bunu açıklar.
3. PCM, 20 ms'lik bloklar halinde çekirdeğe verilir.

**Dosyalar.** `quic/AudioCapture.kt`, `quic/CaptureService.kt`, Mac `Quic/CastController.swift` (ses isteği).

**Testler (beklenen sonuç).** Birim: 20 ms blok bölücü (verilen PCM akışı tam 960 örnekli bloklara bölünür, artık bir sonrakine taşınır). Cihaz: ses isteği onay penceresini açar; ekran yansıtma açıkken ikinci onay istenmez; `RECORD_AUDIO` reddedilince anlaşılır mesaj.

**Bitti ölçütü.** Android sesi 20 ms bloklar hâlinde çekirdeğe ulaşıyor.

### [ ] 4.3 Opus kodlama (çekirdek)

**Yapılacaklar.** Opus (libopus binding'i, arm64'e statik): 20 ms frame, 128 kbps stereo, in-band FEC açık, sessizlikte DTX. Paket başlığı 4.1'e göre; `seq` 16 bit sarar, `timestamp_us` oturum başından itibaren monotonik.

**Dosyalar.** `quic-core/src/opus.rs`, `quic-core/Cargo.toml`.

**Testler (beklenen sonuç).** Rust: kodla→çöz gidiş-dönüşte sinüs testinde SNR eşiği (≥ 20 dB, onaylı eşik); DTX'te sessizlik paketleri boyut olarak küçük; `seq` sarma sınırı doğru; yanlış boyutlu PCM hata verir.

**Bitti ölçütü.** Opus paketleri üretiliyor ve çözülüyor.

### [ ] 4.4 Taşıma yolu A: QUIC DATAGRAM (varsayılan)

**Yapılacaklar.** Paket quinn DATAGRAM'ı ile gönderilir; Mac, 0.4'te doğrulanan Swift API ile alır (`group.extract` + `isDatagram`, shim yok). Gönderme tamponu doluysa en eski paket atılır (gecikme birikmesin). Oturum ses stream'i yoktur; kontrol (başlat/durdur) oturum stream'indedir.

**Dosyalar.** `quic-core/src/audio_dgram.rs`, `Quic/AudioDatagramReceiver.swift`.

**Testler (beklenen sonuç).** Süreç içi loopback testi: 1000 paket sıralı gelir; yapay %2 kayıpta alınan sayı ≈ %98; tampon doluluğunda eski paket atılır. Cihaz: 60 sn akış, Mac tarafı paket sayacı ≥ %99,9 (LAN) ve **ses + video birlikte yük altında** (60 video stream/sn + 50 ses paketi/sn) aynı eşik; 0.4 DATAGRAM'ı yalnız hafif yükte (17,5 kB/sn) ölçtü. Eşik kaçarsa 4.6 devreye girer.

**Bitti ölçütü.** Ses paketleri DATAGRAM ile Mac'e ulaşıyor.

### 4.5 (silindi, 0.12) Taşıma yolu B: kısa uni stream'ler

**0.12'de silindi (kullanıcı onaylı 2026-11-19).** Koşulu ("~110 stream/sn kapısı geçtiyse **ve** DATAGRAM kaldıysa") hiçbir durumda sağlanamaz: DATAGRAM kapısı geçti, ~110 stream/sn kapısı telefonda kaldı (p99 video 30,5 ms, ses 34,4 ms; eşik 20 ms). 4.6–4.11 başka yerlerden atıflı olduğu için numaralar kaymasın diye başlık kalır; bu aşama uygulanmaz ve faz tamamlanma sayımına girmez.

### [ ] 4.6 Taşıma yolu C (koşullu): ayrı UDP soketi + AEAD

**Koşul (0.12'de yeniden hedeflendi, kullanıcı onaylı 2026-11-19).** Yalnız 4.4'ün **ses + video birlikte yük** testi (≥ %99,9, LAN) kalırsa uygulanır. Eskiden "DATAGRAM ve stream yolları kaldıysa" idi; stream yolu zaten kapalı (4.5 silindi). 0.4 DATAGRAM'ı yalnız hafif yükte (17,5 kB/sn) ölçtü.

**Yapılacaklar.**
1. Port ve anahtar `q.offer.audio` ile E2E kanaldan gelir; Mac ayrı bir UDP dinleyici açar, Android `DatagramSocket` ile gönderir.
2. Şifreleme: oturum anahtarından yön ve kanal etiketiyle türetilmiş **yön başına ayrı anahtar**, sayaç nonce'lu ChaCha20-Poly1305. **`ClipCodec` kullanılamaz:** nonce cache tüm frame tiplerince paylaşılıyor (4096 sınır, 240 sn ufuk); 50 paket/sn bu cache'i doldurup `cmd` replay korumasını zayıflatır.
3. Sıra dışı paketler için WireGuard tarzı kayan replay penceresi (2048 bit); pencere dışı/tekrar eden paket atılır.
4. Anahtar ve port loglanmaz; AEAD vektörleri `quic-control.json`'a yazılır.

**Dosyalar.** `quic-core/src/audio_udp.rs`, `Quic/AudioUDPReceiver.swift`, vektörler.

**Testler (beklenen sonuç).** Vektör: sabit anahtar/sayaç/yük → sabit şifreli bayt (Swift/Rust eşit); replay penceresi birim testleri (tekrar, çok eski, ileri atlama, sarma); bozulmuş paket doğrulamada reddedilir; `ClipCodec` nonce cache'ine ses paketi **girmez** (test: 10.000 ses paketi sonrası `cmd` replay koruması hâlâ çalışıyor).

**Bitti ölçütü.** Ayrı UDP yolu güvenli ve vektörle sabit (4.4 yük testi geçerse bu aşama, 4.4 kapanırken kullanıcı onayıyla plandan silinir).

### [ ] 4.7 Mac çalma: jitter buffer, FEC/PLC, saat kayması, çıkış

**Yapılacaklar.**
1. Adaptif jitter buffer: hedef 40 ms, aralık 20–120 ms; `seq` ile yeniden sıralama.
2. Kayıp paket: önce bir sonraki paketteki in-band FEC, yoksa Opus PLC.
3. Saat kayması: iki cihazın ses saati birebir aynı değil; buffer doluluğuna göre çok küçük oranlı yeniden örnekleme, yoksa dakikalar içinde buffer taşar ya da boşalır.
4. Çıkış `AVAudioEngine` source node ile; kullanıcı Mac'teki çıkış cihazını seçebilir (ayarlarda).

**Dosyalar.** `Quic/AudioPlayer.swift`, `Quic/JitterBuffer.swift` (saf Swift), `mac/Tests/JitterBufferTests.swift`.

**Testler (beklenen sonuç).** Saf Swift birim testleri sentetik akışlarla: sıra dışı paketler doğru sıraya girer; %2 kayıpta FEC/PLC çağrılır ve boşluk kalmaz; +%0,01 saat kayması 10 dk simülasyonda buffer taşmaz/boşalmaz (resampling oranı sınırlı); hedef aralığı aşan jitter'da buffer 120 ms'e kadar büyür ve geri küçülür. Cihaz: çıkış cihazı seçimi çalışır.

**Bitti ölçütü.** Mac'te kesintisiz, sınırlı gecikmeli ses çalıyor.

### [ ] 4.8 Ses–video senkronu

**Yapılacaklar.** Ekran yansıtma da açıksa ses ve görüntü aynı saatten gelen `pts` ile senkronlanır: Android'de ses ve video zaman damgaları aynı monotonik kaynaktan (`SystemClock.elapsedRealtimeNanos`) türetilir; Mac, video gösterim zamanını ses saatine göre ayarlar (fark eşiği aşarsa video frame düşürür/bekletir).

**Testler (beklenen sonuç).** Birim: iki akış için zaman damgası eşleştirme (sabit ofset, kayma); fark eşiği aşılınca doğru düzeltme. Cihaz: tık/flaş test videosunda ses–görüntü farkı ≤ 40 ms (onaylı eşik).

**Bitti ölçütü.** Ses ve görüntü birlikte akarken senkron.

### [ ] 4.9 Telefon tarafındaki ses, opt-out uyarısı, UX

**Yapılacaklar.**
1. Telefon tarafındaki ses, **0.9 sonucuna göre** karara bağlanır: yakalama telefon ses seviyesinden bağımsızsa oturum başlayınca medya sesini kısmayı öner ya da otomatik kıs ve bitince geri al; değilse ses iki cihazda birden çalar ve bu bilinen sınır olarak belgelenir.
2. Yakalamayı kapatan (opt-out) uygulamada kullanıcıya açıklayıcı uyarı (sessiz kalma nedeni): Mac'te ve telefon bildiriminde.
3. UX notu: yalnız ses istense bile ekran paylaşımı onayı çıkar; bildirim metni bunu söyler.

**Testler (beklenen sonuç).** Birim: opt-out tespiti (uzun süre sıfır RMS + bilinen uygulama) uyarı üretir; ses kısma/geri alma durum makinesi oturum sonunda önceki ses seviyesini geri yükler. Cihaz: YouTube ve Chrome/Samsung Müzik (sabit ton) yakalanır; **Spotify yakalanamaz** (0.9: çalıyor, oturum PLAYING, yakalama −120 dBFS) ve açıklayıcı uyarı görünür (bulgu 83).

**Bitti ölçütü.** Kullanıcı sessizliğin ve çift sesin nedenini biliyor.

### [ ] 4.10 Dokümantasyon güncellemesi (Faz 4)

**Yapılacaklar.** `mobile/CLAUDE.md`, `mac/CLAUDE.md` (`AudioPlayer`, `JitterBuffer`), kök `CLAUDE.md` (ses yolu ve `ClipCodec` kısıtı), `TECHNICAL.md`, `protocol-vectors/README.md`, `RoadMap.md`.

**Testler (beklenen sonuç).** Atıflar gerçek; seçilen taşıma yolu doğru anlatılmış.

**Bitti ölçütü.** Dokümanlar kodla uyumlu.

### [ ] 4.11 Faz 4 genel testi

**Beklenen sonuç.** Tüm bileşen testleri geçer; cihazda: (1) YouTube sesi (ve sabit tonlu kaynak) Mac'te **≤ 150 ms** gecikmeyle çalar (Spotify yakalanamıyor, 0.9) (ölçüm: telefon ve Mac hoparlöründen çıkan tık sesi üçüncü bir cihazla kaydedilir, iki tık arası fark); (2) %2 yapay kayıpta duyulur kopma yok; (3) 1 saatlik oturumda buffer kayması yok; (4) opt-out eden uygulamada (Spotify) açıklayıcı uyarı; (5) ekran yansıtma açıkken ses ve görüntü senkron; (6) ikinci onay istenmiyor; (7) mevcut özellikler regresyonsuz.

---

## [ ] Faz 5 — Kamera ve mikrofonu Mac'e sanal cihaz olarak verme

Faz ikiye bölünür çünkü dağıtım maliyetleri çok farklıdır: **5a** (sanal kamera, uygulamanın içinde gelen bir system extension) ve **5b**
(sanal mikrofon, yönetici yetkisiyle kurulan bir `.pkg`). Önce yalnız kamera çıkarılabilir; 5b ertelenebilir (kullanıcı onayıyla). Her ikisi de
yalnız LAN'da çalışır; Faz 3/4 pipeline'larını kullanır. Büyüklük: **L + L**. Bağımlılık: 5a → Faz 3; 5b → Faz 4. Faz 0'daki "Camera Extension çalışıyor" kapısı **geçti** (0.11), bu faz donmuyor.

### [ ] 5.1 Ortak Android başlatma (kamera ve mikrofon)

**Amaç.** Android `camera`/`microphone` tipli foreground service'leri arka plandan başlatmaya izin vermediği için kullanıcı dokunuşuyla başlatmak.

**Yapılacaklar.**
1. Akış: Mac `q.req {kind:"cam"}` → Android bildirimi → kullanıcı dokunur → şeffaf activity `camera` (5b'de `microphone`) tipli foreground service'i başlatır ve kapanır.
2. Manifest: `FOREGROUND_SERVICE_CAMERA`, `FOREGROUND_SERVICE_MICROPHONE`, `CAMERA`, `RECORD_AUDIO` (çalışma zamanı izinleri lazily, `blocked` açıklamasıyla).
3. Servis kararı Faz 3.1'deki `CaptureService`'e uyar (ya da ayrı servis, orada verilen karara göre).

**Dosyalar.** `quic/CamLaunchActivity.kt`, `AndroidManifest.xml`, `quic/CaptureService.kt`.

**Testler (beklenen sonuç).** Cihaz: bildirim dokunuşu kamera servisini başlatır; izin reddi/`blocked` anlaşılır mesajla biter; bildirim dokunulmazsa Mac zaman aşımı mesajı gösterir; servis oturum bitince durur. `bun run lint` ve JVM testleri geçer.

**Bitti ölçütü.** Kamera/mikrofon servisi kullanıcı dokunuşuyla güvenle başlıyor.

### [ ] 5.2 (5a) Android kamera akışı

**Yapılacaklar.** CameraX `Preview` → MediaCodec Surface; ön/arka kamera (oturum stream'inden anahtarlanır), 720p ya da 1080p, 30 fps. Framing Faz 3 ile aynı, stream tipi `0x03`; bitrate denetleyicisi Faz 3.5'tekiyle paylaşılır.

**Dosyalar.** `quic/CameraEncoder.kt`, `src/test/.../CameraConfigTest.kt`.

**Testler (beklenen sonuç).** Birim: seçilen çözünürlük/fps için kodlayıcı konfigürasyonu; kamera değişiminde yeniden kurulum durum makinesi. Cihaz: ön ve arka kamera 720p/1080p akar; kamera değişince `ConfigChange` gider; Mac tarafı (5.5'e kadar) paket sayacıyla doğrulanır.

**Bitti ölçütü.** Android kamera frame'leri `0x03` stream'iyle Mac'e akıyor.

### [ ] 5.3 (5a) Mac Camera Extension hedefi

**Yapılacaklar.** `mac/project.yml`'e Camera Extension hedefi. Extension iki stream sunar: diğer uygulamaların okuduğu **source** ve ana uygulamanın frame ittiği **sink**. Extension sandbox'ta ve ağsız çalışır; frame'ler ana uygulamadan sink üzerinden gelir. Aygıt adı "Link To Mac Kamera". *(0.12, 0.11 bulgu 91–93: yapı spike'ta kanıtlandı. XcodeGen `type: system-extension` + `embed: true` uzantıyı `Contents/Library/SystemExtensions/` altına koyar; `PRODUCT_NAME` bundle id'ye eşit olmalı; uzantı `app-sandbox` + takım önekli `application-groups` ile imzalanır ve `CMIOExtensionMachServiceName` bu grubun önekiyle başlar; cihaz için sabit UUID; imzalı derleme Release ve `ENABLE_DEBUG_DYLIB=NO ENABLE_PREVIEWS=NO`. Başlangıç noktası: `spikes/mac-camera-ext/` (atılabilir). Sink stream spike'ta yoktu, doğrulanmadı.)*

**Dosyalar.** `mac/CameraExtension/` (provider, device, source/sink stream), `mac/project.yml`.

**Testler (beklenen sonuç).** Hedef derlenir (`xcodegen generate` + `xcodebuild`); extension paketi uygulamanın `Contents/Library/SystemExtensions/` altına gömülür (`ls` ile doğrulanır); Info.plist anahtarları doğru. Sahte bir frame üreteciyle (etkinleştirmeden) provider birim testleri.

**Bitti ölçütü.** Extension derleniyor ve uygulama paketine gömülüyor.

### [ ] 5.4 (5a) Etkinleştirme, imzalama, dağıtım

**Yapılacaklar.**
1. `OSSystemExtensionRequest` ile etkinleştirme; kullanıcı Sistem Ayarları'ndan onaylar. Ayarlarda "Sanal kamerayı kur" düğmesi ve durum göstergesi (kurulu/onay bekliyor/hata).
2. Koşullar: uygulama `/Applications` altında, Developer ID ile imzalı ve notarize, System Extension yeteneği olan provisioning profile ve `com.apple.developer.system-extension.install` entitlement'ı. `/Applications` dışındaysa açık uyarı.
3. `mac/scripts/build-release.sh` güncellenir: profili gömer, extension'ı uygulamadan önce (içten dışa) imzalar, hardened runtime + notarize + staple.
4. **Ön koşul, sizin portal adımınız (0.11 bulgu 91, 98):** gerçek `dev.grkn.LinkToMac` için ayrı **explicit App ID + System Extension yeteneği + Developer ID profili** (spike ayrı kimlikle yapıldı, gerçek kimlik kayıtlı değil; ~5 dk). Profil **yalnız ana uygulamaya** gömülür (`Contents/embedded.provisionprofile`); uzantı **profilsiz** ve uygulamadan önce imzalanır (spike ve OBS böyle çalıştı). `LinkToMac.entitlements` (bugün yalnız Bluetooth) `com.apple.developer.system-extension.install`, `com.apple.application-identifier`, `com.apple.developer.team-identifier` ile genişler (ikisi profille eşleşmeli); uzantı için ayrı entitlements dosyası.
5. Tuzaklar (bulgu 94): entitlements plist'inde **XML yorumunun içinde `--` olmaz** (AMFI reddeder, `plutil -lint` kabul eder); `codesign … | grep -q` `pipefail` altında yarışır, çıktı önce değişkene alınır; `--deep` kullanılmaz.
6. Kaldırma (bulgu 97): `deactivationRequest` hızlı ve parolasızdır, kamera hemen kaybolur, ama kayıt **yeniden başlatmaya kadar** `terminated waiting to uninstall on reboot` kalır; Ayarlar'da bu durum açıkça gösterilir.

**Dosyalar.** `Quic/VirtualCameraInstaller.swift`, `SettingsWindow.swift`, `mac/scripts/build-release.sh`, `mac/Resources/LinkToMac.entitlements`.

**Testler (beklenen sonuç).** Birim: kurulum durum makinesi (sahte `OSSystemExtensionRequest` temsilcisi): talep → onay bekliyor → kuruldu/hata. Cihaz (imzalı build): `systemextensionsctl list` extension'ı "activated enabled" gösterir; `system_profiler SPCameraDataType` "Link To Mac Kamera"yı listeler; `/Applications` dışından çalıştırınca uyarı çıkar (0.11'de `/Applications` dışından etkinleştirme **denenmedi**: bu testte gerçek davranış ölçülür, uyarı bir varsayımdır); `notarytool` ve `spctl --assess` başarılı.

**Bitti ölçütü.** İmzalı/notarize build'de sanal kamera kurulup görünür hâle geliyor.

### [ ] 5.5 (5a) Frame köprüsü ve yer tutucu

**Yapılacaklar.** Ana uygulama H.264'ü VideoToolbox ile `CVPixelBuffer`'a çözer ve extension'ın sink stream'ine yazar. Telefon bağlı değilken (ya da yayın durunca) "Telefon bağlı değil" yer tutucu frame'i gösterilir; uygulamalar kamerayı kaybetmez, bağlantı kopunca çökmez.

**Dosyalar.** `Quic/CameraBridge.swift`, `CameraExtension/Placeholder.swift`.

**Testler (beklenen sonuç).** Birim: örnek H.264 NAL'larından `CVPixelBuffer` üretimi (boyut/format doğru); yer tutucu frame'inin boyutu aktif akışla aynı. Cihaz: FaceTime'da telefon görüntüsü akar; telefon bağlantısı kesilince görüntü yer tutucuya geçer, FaceTime kamerayı kaybetmez ve çökmez.

**Bitti ölçütü.** Telefon kamerası Mac uygulamalarında canlı, kopmada yer tutucu.

### [ ] 5.6 (5a) Sparkle güncellemesi ve extension sürümü

**Yapılacaklar.** Sparkle güncellemesi extension'ın sürümünü değiştirdiğinde yeniden etkinleştirme isteği (`replacement` akışı: `actionForReplacingExtension`); eski sürüm kaldırılırken kamera kullanan uygulamalar için davranış denenir. Build numarası extension'da uygulamayla birlikte artar.

**Testler (beklenen sonuç).** Cihaz: sürüm N → N+1 Sparkle güncellemesi sonrası kamera çalışmaya devam eder (gerekirse tek onay istemi); `systemextensionsctl list` tek (yeni) sürümü gösterir.

**Bitti ölçütü.** Güncelleme sonrası sanal kamera bozulmuyor.

### [ ] 5.7 (5a) Dokümantasyon ve 5a kabul testi

**Yapılacaklar.** `mac/CLAUDE.md` (`CameraExtension/`, kurulum akışı, `build-release.sh` değişikliği), kök `CLAUDE.md`, `TECHNICAL.md` §10 (imza/notarize/entitlement), `RoadMap.md`.

**Testler (beklenen sonuç).** FaceTime, Zoom ve Chrome'da Meet "Link To Mac Kamera"yı görür; gecikme ≤ 200 ms; bağlantı kopunca uygulama çökmez, yer tutucuya geçer; Sparkle güncellemesinden sonra kamera çalışır.

**Bitti ölçütü.** 5a kabul ölçütleri karşılanıyor.

### [ ] 5.8 (5b) Android mikrofon akışı

**Yapılacaklar.** `AudioRecord` kaynağı `VOICE_COMMUNICATION` (cihazın yankı ve gürültü bastırması devrede) → Opus 48 kHz mono 48 kbps → Faz 4'te seçilen ses taşıması. Başlatma 5.1 akışıyla (`microphone` tipli servis).

**Dosyalar.** `quic/MicCapture.kt`, çekirdekte mono/48 kbps Opus konfigürasyonu.

**Testler (beklenen sonuç).** Birim: mono 20 ms blok bölücü ve Opus konfigürasyonu; Rust gidiş-dönüş SNR eşiği. Cihaz: mikrofon paketleri Mac'e ulaşır (paket sayacı ≥ %99,9); yankı bastırma etkin (kayıt dinlenir).

**Bitti ölçütü.** Mikrofon sesi Mac'e akıyor.

### [ ] 5.9 (5b) Mac HAL plug-in (Audio Server Plug-in)

**Yapılacaklar.**
1. HAL plug-in paketi `/Library/Audio/Plug-Ins/HAL` altına kurulur, `coreaudiod` yükler. Başlangıç için libASPL ya da BlackHole kaynak kodu incelenir. Saf C/C++; uygulamanın Swift kodu ve bağımlılık kuralı etkilenmez.
2. Plug-in `coreaudiod` sandbox'ında çalışır; ana uygulamayla iletişim `Info.plist`'te tanımlanan mach servisi + paylaşımlı bellekte ring buffer.
3. Aygıt adı "Link To Mac Mikrofon"; telefon bağlı değilken sessizlik üretir.

**Dosyalar.** `mac/AudioPlugin/` (C/C++), ana uygulamada `Quic/MicBridge.swift`.

**Testler (beklenen sonuç).** Ring buffer birim testi (C/Swift; tek üretici/tek tüketici, taşma/boşalma, sarma); derleme ve imza; makinede `system_profiler SPAudioDataType` "Link To Mac Mikrofon"u listeler, Ses MIDI Kurulumu'nda görünür.

**Bitti ölçütü.** Sanal mikrofon sistemde görünüyor ve ana uygulamadan ses alıyor.

### [ ] 5.10 (5b) Saat kayması

**Yapılacaklar.** Faz 4.7'deki yöntemle (buffer doluluğuna göre küçük oranlı yeniden örnekleme) plug-in tarafı ring buffer'ının taşma/boşalmasını önlemek.

**Testler (beklenen sonuç).** Saf birim: ±%0,01 kayma simülasyonunda 1 saatlik sentetik akışta buffer taşmaz/boşalmaz. Cihaz: 1 saatlik görüşmede kayma veya kopma yok.

**Bitti ölçütü.** Uzun görüşmede ses kaymıyor.

### [ ] 5.11 (5b) `.pkg` dağıtımı, kurulum ve kaldırma

**Yapılacaklar.** Ana uygulama sürüklenip bırakılan `.app` olarak kalır. Mikrofon, uygulama içinden "Sanal mikrofonu kur" ile indirilen ve notarize edilmiş ayrı bir `.pkg` ile kurulur (yönetici şifresi ister, `coreaudiod` yeniden başlatılır). Kaldırma yolu da sunulur (plug-in ve artıkları temizler). Güncellemelerde plug-in sürümü kontrol edilir ve gerekirse yeniden kurulum istenir.

**Dosyalar.** `mac/scripts/build-virtual-mic-pkg.sh`, `Quic/VirtualMicInstaller.swift`, ayarlar arayüzü.

**Testler (beklenen sonuç).** `pkgutil --check-signature` ve `notarytool` başarılı; kurulumdan sonra `ls /Library/Audio/Plug-Ins/HAL` plug-in'i gösterir; kaldırmadan sonra aynı dizinde ve `pkgutil --pkgs` çıktısında artık yok; `coreaudiod` yeniden başlar ve sistem sesi bozulmaz.

**Bitti ölçütü.** Mikrofon kurulup tam kaldırılabiliyor.

### [ ] 5.12 (5b) Dokümantasyon ve 5b kabul testi

**Yapılacaklar.** `mac/CLAUDE.md` (`AudioPlugin/`, `.pkg` dağıtımı), kök `CLAUDE.md`, `TECHNICAL.md`, `RoadMap.md`.

**Testler (beklenen sonuç).** FaceTime, Zoom ve Meet "Link To Mac Mikrofon"u görür; 1 saatlik görüşmede ses kayması veya kopma yok; plug-in kaldırıldığında sistemde artık kalmaz.

**Bitti ölçütü.** 5b kabul ölçütleri karşılanıyor (ya da 5b kullanıcı onayıyla ertelendi ve planda öyle yazıldı).

### [ ] 5.13 Faz 5 genel testi

**Beklenen sonuç.** Tüm bileşen testleri geçer; kamera ve mikrofon birlikte aynı görüşmede çalışır; telefon bağlantısı kopup gelince ikisi de toparlanır; Sparkle güncellemesi sonrası ikisi de çalışır; ekran yansıtma/ses ile eş zamanlı kullanımda gecikme hedefleri tutar; mevcut özellikler regresyonsuz.

---

## [ ] Faz 6 — Sağlamlaştırma, QoS ve test

Maddelerin çoğu fazların içinde azar azar yapılır; Faz 6 eksikleri toplar. **Legacy kaldırma bu fazda yok: WS/relay katmanı kalıcı.**
Büyüklük: **S–M**. Bağımlılık: Faz 1–5 (Faz 7'den bağımsız).

### [ ] 6.1 QoS: bant genişliği payı ve öncelikler

**Yapılacaklar (0.7 sonucuna göre yeniden yazıldı, kullanıcı onaylı 2026-11-18; "%50 × tahmini bant genişliği" kararı kalktı, çünkü kapasite oynuyor ve sabit pay güvenilir değil).**
1. Gerçek zamanlı oturum (ekran, kamera) açıkken Mac → telefon QUIC dosya hızı `DelayRateController` ile ayarlanır (0.7 madde 6): Mac'e gelen her video stream'inden `d = varış − telefon damgası`; kuyruk tahmini = son 0,6 sn'nin medyanı − sakin seviye (30 sn'lik pencere medyanlarının p10'u); 100 ms'de bir `tick`; eşikler 7 / 3 ms; hız tabanı 2 MB/sn (ürün politikası: 1 GiB ≈ 8,5 dk; **ayar olarak değiştirilebilir**), tavan 40 MB/sn, başlangıç 2 MB/sn + yavaş başlangıç; hız tabandayken sürekli yüksek kuyruk ortam sayılır (ortam payı).
2. Telefon → Mac yönünde quinn stream öncelikleri: oturum stream'i > ses > video > dosya. Ses ayrı UDP'ye düştüyse onun için öncelik yok; dosya trafiğinin hız sınırı korur.
3. Mac → telefon yönünde Network.framework öncelik sunmadığı için uygulama seviyesinde hız sınırı: 2.5'te eklenen token-bucket arayüzü + madde 1'in denetleyicisi.
4. Denetleyici yalnız video akarken çalışır: video yoksa (oturum yok ya da 2 sn'den uzun duraklama) sinyal yoktur, hız tutulur; **oturum bitince sınırlama kalkar ve dosya tam hıza döner**. "Gerçek zamanlı oturum aktif" bayrağı denetleyiciyi açıp kapatır.
5. Bilinen sınırlar, bu fazda ele alınacak: 30 sn+ süren kesintisiz kuyruk sakin seviye olur ("geç gelen"); periyodik "hızı kısa düşür, sakin seviyeyi yenile" sondası; eşikler tek kampüs ağında ayarlı, **ev Wi-Fi'sinde ve farklı AP'lerde yeniden doğrulanır**.

**Testler (beklenen sonuç).** Birim: `DelayRateController` (32 test, 0.7'de yazıldı: her kural, akışkan darboğaz simülasyonları, ortam sıçraması) + oturum bayrağı durum makinesi; öncelik sırası yapılandırması. Cihaz: ekran yansıtma açıkken 10 GB dosya akarken video p95 gecikmesi hedefte (≤ 120 ms uçtan uca) kalır ve eşleştirilmiş ölçümde (`spikes/quic/qos-pair-ping.sh`, `auto`) video etkisi ≤ 20 ms, ortalama dosya hızı ≥ 4 MB/sn (kampüs ağında; ev Wi-Fi'sinde ayrıca kaydedilir); oturum kapanınca dosya hızı tam hıza döner.

**Bitti ölçütü.** Dosya trafiği gerçek zamanlı akışı bozmuyor.

### [ ] 6.2 WS kontrol linki ve ağır transfer

**Yapılacaklar.** WS kontrol linki aynı Wi-Fi'ı paylaşır: 10 GB transfer sırasında pano, bildirim ve medya kontrolü gecikmesi ölçülür; artarsa dosya hız sınırı her zaman açık tutulur.

**Testler (beklenen sonuç).** 10 GB transfer sürerken pano kopyası Mac'e ≤ 1 sn (onaylı eşik, mevcut gecikmenin 2 katı içinde), medya komutu ≤ 500 ms; aşılırsa her zaman açık hız sınırı devreye alınır ve ölçüm tekrarlanır.

**Bitti ölçütü.** Kontrol düzlemi gecikmesi ağır transferde de kabul edilebilir.

### [ ] 6.3 Stres testi

**Yapılacaklar.** Ekran + ses + 10 GB transfer + pano trafiği aynı anda, 30 dk.

**Testler (beklenen sonuç).** Ses gecikmesi hedefin (150 ms) altında; ekran gecikmesi hedefte; kopma/çökme yok; bellek iki tarafta sabit; transfer sonunda SHA-256 eşit; pil ve sıcaklık kaydedilir.

**Bitti ölçütü.** Üç yük bir arada kararlı.

### [ ] 6.4 Gözlemlenebilirlik

**Yapılacaklar.** Geliştirme sürümünde qlog (qvis ile incelenir), release'te kapalı. Diagnostics raporunda QUIC bölümü genişler: RTT, kayıp, aktif kanallar, bitrate. IP, port ve anahtar materyali yok; `sanitize.ts` kurallarına tabi.

**Dosyalar.** `quic-core` (qlog özelliği `cfg(debug_assertions)`), `build-report.ts`, `sanitize.ts`.

**Testler (beklenen sonuç).** Release derlemesinde qlog dosyası üretilmez (APK içinde özellik kapalı, test: yapılandırma bayrağı); debug'da qvis ile açılabilir dosya üretilir; `bun run test`: rapor yeni alanları içerir ve hassas değer taşımaz; `check-log-privacy` temiz.

**Bitti ölçütü.** Sorun giderme verisi var, gizlilik korunuyor.

### [ ] 6.5 Test altyapısı: UDP proxy ve ağ koşulları

**Yapılacaklar.** `tools/udp-proxy/`: paket düşüren ve geciktiren bir UDP proxy; iki uç arasında senaryo betikleri (kayıp %0/%2/%5, gecikme/jitter, bant daraltma). macOS Network Link Conditioner profilleri belgelenir.

**Testler (beklenen sonuç).** Proxy birim testi (belirlenen kayıp oranına ±%0,5 uyar, gecikme dağılımı doğru); senaryo betikleri tekrarlanabilir sonuç verir.

**Bitti ölçütü.** Ağ koşulları tekrarlanabilir biçimde üretilebiliyor.

### [ ] 6.6 Geçişler ve uyku

**Yapılacaklar ve testler (beklenen sonuç).**
- QUIC oturumu sürerken Wi-Fi → mobil veri: link relay'e düşer, oturum temiz kapanır; 1 GiB altı dosya WS'den devam eder, üstü duraklayıp LAN dönünce sürer.
- Mac uykuya geçip uyanma: oturum temiz kapanır, uyanınca isteğe bağlı yeniden açılır; dosya transferi kaldığı yerden sürer.
- Telefon hotspot'u üzerinden bağlantı belgelenir (kurumsal/okul Wi-Fi'ı UDP'yi ya da istemciler arası trafiği engelliyorsa LAN-direct zaten çalışmaz; relay'de dosya WS'den gider, medya "aynı Wi-Fi gerekli" der).

**Bitti ölçütü.** Geçiş senaryoları belgeli ve geçiyor.

### [ ] 6.7 Pil

**Yapılacaklar ve testler (beklenen sonuç).** QUIC oturumu yokken boştaki tüketim değişmemeli (mevcut ölçümle karşılaştır: 1 saatlik boşta, fark ölçüm hatası içinde); 1 saatlik ekran yansıtma tüketimi kaydedilir ve `docs` altında belgelenir.

**Bitti ölçütü.** Pil etkisi ölçüldü; boşta regresyon yok.

### [ ] 6.8 Hardened runtime ve notarize doğrulaması

**Yapılacaklar.** Notarize edilmiş build'de, temiz bir Mac'te: UDP dinleyici, Local Network izni, Camera Extension (5a) ve sanal mikrofon `.pkg` (5b) kontrol edilir. TECHNICAL.md §10'daki "doğrulanmamış" maddeler listesine eklenir; mevcut açık maddeler (ekran kilidi, BLE, LAN sunucu, bildirimler, Sparkle güncellemesi) aynı turda yeniden doğrulanır.

**Testler (beklenen sonuç).** Temiz Mac'te ilk açılışta yerel ağ izni istenir ve verilince QUIC oturumu açılır; kamera/mikrofon görünür; ekran kilidi (`SACLockScreenImmediate`), BLE yakınlık, bildirimler ve Sparkle güncellemesi çalışır. Başarısız her madde, `RoadMap.md`'de açık madde olarak kalır.

**Bitti ölçütü.** Notarize build'in QUIC ile birlikte tüm sistem özellikleri doğrulandı.

### [ ] 6.9 Sürüm uyumu, paketleme, güvenlik

**Yapılacaklar.**
1. Uyumluluk `caps` ile: `q1` bildirmeyen peer'e QUIC özellikleri sunulmaz, eski davranış sürer. Protokol sürümü artınca `q2` eklenir, `q1` bir süre desteklenir.
2. Dağıtım mevcut kanallarla: Mac'te Sparkle + notarize, Android'de uygulamanın kendi APK güncelleyicisi. Rust `.so` APK boyutunu büyütür; yalnız `arm64-v8a` paketlenir (boyut farkı kaydedilir).
3. Ayrı sertifika iptali gerekmez: QUIC sunucu kimliği uzun ömürlü ama fingerprint her offer'da E2E kanaldan doğrulanır; güven pairing anahtarından gelir. **Unpair'de kimlik de yeniden üretilir.** Mac'te Unpair anahtarı döndürünce eski telefon `cmd` gönderemez, dolayısıyla QUIC oturumu da açamaz.

**Testler (beklenen sonuç).** Birim: `caps` kapısı (`q1` yok → özellik kapalı); Unpair sonrası kimlik parmak izi değişir ve eski telefonun `q.req`'i `cmd` aşamasında düşer. Cihaz: APK boyutu önceki sürümle karşılaştırılır; Unpair + yeniden eşleşme sonrası QUIC oturumu açılır.

**Bitti ölçütü.** Sürüm uyumu ve Unpair güvenliği doğrulandı.

### [ ] 6.10 Dokümantasyon

**Yapılacaklar.** `TECHNICAL.md`'ye yeni bölüm **§5.6 QUIC veri düzlemi**, data paths tablosuna yeni satırlar; `RoadMap.md` güncellemesi; `mobile/CLAUDE.md`, `mac/CLAUDE.md`, kök `CLAUDE.md` ve `README.md` (kullanıcıya görünen özellikler); `docs/diagrams/build.mjs`'te QUIC oturum akışı diyagramı (SVG + PNG üretimi, repo kuralı: ASCII değil görsel).

**Testler (beklenen sonuç).** Atıflar gerçek (grep); `node docs/diagrams/build.mjs` hatasız çalışır ve üretilen `.svg` + `.png` commit edilebilir durumda.

**Bitti ölçütü.** Doküman seti kodla ve birbiriyle uyumlu.

### [ ] 6.11 Faz 6 genel testi

**Beklenen sonuç.** Tüm bileşen testleri geçer (Mac, Android JVM, JS, Rust, relay `typecheck`/`smoke`); QoS, stres, geçiş, pil ve notarize doğrulamaları tamamlanmış; **tüm mevcut özellikler** (pano metin/görsel, dosya, bildirim, SMS, kilit, pil, medya, BLE yakınlık, LAN/relay geçişi) QUIC açıkken ve kapalıyken regresyonsuz.

---

## [ ] Faz 7 — Mac'ten arama kontrolü (QUIC'siz)

Arama kontrolü birkaç küçük mesajdan ibarettir: Faz 1'deki iki yönlü `cmd` ve `stat` frame'leriyle yapılır, relay üzerinden LAN dışında da çalışır.
Arama sesi telefonda kalır. Büyüklük: **S–M**. Bağımlılık: yalnız Faz 1. Sunucu (`server/`) değişmez.

### [ ] 7.1 One UI ön doğrulaması (ertelenen madde)

**Amaç.** Faz 7'ye başlarken Samsung'da arama bildirimini kimin gönderdiğini ve neyi taşıdığını görmek; 7.4 ve 7.8'in kararı buna bağlı.

**Yapılacaklar.** S24'te bir test `NotificationListenerService` kaydı: gelen arama, aktif arama ve rehberde olmayan numara için bildirimin `packageName`, `category`, `flags` (ongoing), aksiyon sayısı/sırası/etiketleri ve metinde numara/ad olup olmadığı kaydedilir (numara/ad değerleri sonuç dosyasına yazılmaz, yalnız "var/yok"). Bildirimi gönderen paket, `TelecomManager.getDefaultDialerPackage()` ile karşılaştırılır (in-call UI ayrı bir paket olabilir).

**Testler (beklenen sonuç).** Üç senaryo için tablo dolu (paket, kategori, ongoing, aksiyonlar, numara/ad görünürlüğü); `actionIntent.send()` ile Cevapla/Reddet/Kapat aksiyonunun gerçekten çalıştığı elle doğrulanır.

**Bitti ölçütü.** 7.4 filtresinin paket kümesi ve 7.8 yedek yolun gerekliliği belli.

### [ ] 7.2 Mesaj şeması ve vektör

**Yapılacaklar.**
1. Mac → telefon, `cmd`: `call.dial {number}`, `call.answer`, `call.end`.
2. Telefon → Mac, `stat` (opsiyonel `call` alanı): `{state: idle|ringing|active, number?, name?, since?}`; `media` alanı gibi yalnız değişince gönderilir.
3. Rehber ve son aramalar (Mac → telefon → Mac): istek `cmd` (`call.contacts {q?, page}`, `call.recents {page}`); **yanıt telefon → Mac `cmd` olarak** sayfalı gelir (boyut nedeniyle `sms` batch mantığı örnek alınır; relay `cmd`'yi iki yöne olduğu gibi ilettiği için sunucu değişmez). (Karar, 2026-11-14 onaylı: kaynak plandaki "`cmd` + yeni yanıt" bu biçimde uygulanır.)
4. `cmd` E2E şifreli ve tazelik/nonce korumalı olduğu için relay ya da LAN'daki biri sahte arama başlatamaz.
5. Yeni `stat` alanı ve `cmd` eylemleri `protocol-vectors/stat-call.json` ile sabitlenir (`stat-media.json` kalıbı); Swift ve Kotlin aynı dosyayı koşar.

**Dosyalar.** `protocol-vectors/stat-call.json`, `protocol-vectors/README.md`, `Quic/CallControl.swift` (adı `Calls/` altına taşınabilir), `.../CallControl.kt`, iki platformda vektör testi.

**Testler (beklenen sonuç).** Aynı vektörle Swift ve Kotlin: eylem ve stat ayrıştırma, geçersiz `number` (rakam, `+*#` dışı) reddi, sayfa sınırları, yalnız değişince gönderme kuralı; bozuk vektör iki paketi de kırar.

**Bitti ölçütü.** Mesaj şeması vektörle sabit.

### [ ] 7.3 Android: arama başlatma

**Yapılacaklar.** `TelecomManager.placeCall()` + `CALL_PHONE` (çalışma zamanında, lazily). Arka plandan activity açma kısıtına takılmadığı 7.1/7.3 cihaz denemesiyle doğrulanır. Gelen `number` temizlenir (yalnız rakam ve `+*#`), `tel:` URI'siyle verilir; kısa sürede çok sayıda `call.dial` hız sınırıyla reddedilir. Numara loglanmaz.

**Testler (beklenen sonuç).** Birim: numara temizleme ve hız sınırı. Cihaz: Mac'ten `call.dial` telefonda aramayı başlatır; izin yokken Mac'e açıklayıcı hata döner; ekran kapalıyken de çalışır.

**Bitti ölçütü.** Mac'ten arama başlatılıyor.

### [ ] 7.4 Android: gelen arama dalı (notification listener)

**Yapılacaklar.**
1. İzin zaten var (notification access). Arama bildirimi arayanın adını ve Cevapla / Reddet aksiyonlarını, aktif arama bildirimi Kapat aksiyonunu taşır; aksiyonlar `Notification.Action.actionIntent.send()` ile tetiklenir. Ek rol, `ANSWER_PHONE_CALLS` veya `READ_CALL_LOG` gerekmez.
2. **Filtre sırası:** `NotificationListener.onNotificationPosted` mevcut koduyla aynalamadan önce per-app filtresini ve ongoing / FGS / grup özeti filtrelerini uygular. Arama dalı bu filtrelerden **önce** ayrılır: `CATEGORY_CALL` **ve** paket 7.1'de belirlenen kümeye (varsayılan telefon uygulaması; `TelecomManager.getDefaultDialerPackage()`) ait. WhatsApp gibi VoIP uygulamaları da `CATEGORY_CALL` kullanır, onlar dışarıda kalır.
3. Aynı bildirim ayrıca `note` olarak aynalanmaz (Mac'te çift banner olmasın); bildirim kaldırılınca arama durumu kapanır.
4. Per-app filtresini atladığı için arama aynalamanın Ayarlar'da **kendi açma/kapama anahtarı** olur (varsayılan kapalı; `get/setCallForwarding` PREFS_UI, "Mirror media" kalıbı); Settings'te `InlineNotice` ile izin eksikliği gösterilir. Numara ve isim loglanmaz.

**Dosyalar.** `NotificationListener.kt`, `ClipForegroundService.kt` (`get/setCallForwarding`), `SelfAdbModule.kt`, `settings.tsx`, `use-permission-settings.ts`, `src/test/.../CallNotificationTest.kt`.

**Testler (beklenen sonuç).** JVM (sahte `StatusBarNotification` verisini temsil eden saf sınıflandırıcıyla): `CATEGORY_CALL` + varsayılan telefon paketi → arama dalı; `CATEGORY_CALL` + WhatsApp paketi → arama dalı değil (normal `note` yolu); ongoing arama bildirimi arama dalına girer; aynı bildirim `note` olarak gönderilmez; anahtar kapalıyken hiçbir şey gitmez; "include" modunda telefon uygulaması seçili olmasa da arama dalı çalışır. `bun run lint` + `npx tsc --noEmit` temiz.
Cihaz: gelen arama Mac'e arayan adıyla ulaşır.

**Bitti ölçütü.** Gelen arama bilgisi ve aksiyonlar bildirimden güvenle alınıyor, çift banner yok.

### [ ] 7.5 Android: arama durumu

**Yapılacaklar.** Durum için `TelephonyCallback.CallStateListener` + `READ_PHONE_STATE` (çalışma zamanında, lazily): boşta / çalıyor / görüşmede. Bu API numara vermez; numara/ad 7.4'teki bildirimden birleştirilir. `stat.call` yalnız değişince gönderilir (`since` aktif görüşme başlangıcı); Mac peer-online kenarında anlık durum isteyince en güncel durum gönderilir.

**Testler (beklenen sonuç).** Birim: durum + bildirim bilgisinden `stat.call` üretimi (yalnız değişimde); kenar durumları (cevapsız, reddedilen, bekleyen ikinci arama). Cihaz: gerçek arama akışında Mac durumu `idle → ringing → active → idle` takip eder.

**Bitti ölçütü.** Mac arama durumunu doğru ve güncel görüyor.

### [ ] 7.6 Android: rehber ve son aramalar

**Yapılacaklar.** Rehber `READ_CONTACTS` (SMS yansıtma için zaten istenebilir; yeniden kullanılır); son aramalar listesi için `READ_CALL_LOG`, **yalnız bu özellik açılınca** istenir. Yalnız Mac istediğinde, ad + numara, istek üzerine sayfalı gönderilir (7.2). Mac önbelleğe alır. Numara ve isim asla loglanmaz.

**Testler (beklenen sonuç).** Birim: sayfalama (sınırlar, boş sayfa, arama sorgusu `q`); izin yokken boş yanıt + neden. Cihaz: Mac'te rehber araması ve son aramalar telefondakiyle eşleşir; `READ_CALL_LOG` reddedilince son aramalar bölümü gizli kalır, diğerleri çalışır.

**Bitti ölçütü.** Mac rehberi ve son aramaları görüyor.

### [ ] 7.7 Mac arayüzü

**Yapılacaklar.** Tuş takımı, rehber araması, son aramalar (dashboard'da "Calls" sekmesi); gelen arama: mevcut bildirim altyapısıyla Cevapla / Reddet aksiyonlu banner (`UNUserNotification`); aktif arama paneli: süre ve kapat butonu. Özellik Ayarlar'daki anahtara (7.4) bağlı; telefon `caps`'inde ya da `stat.call`'da destek yoksa gizli.

**Dosyalar.** `mac/Sources/LinkToMac/Calls/` (sayfa, banner, panel), `MacNotifier.swift`, `DashboardWindow.swift`, `mac/Tests/CallStateTests.swift`.

**Testler (beklenen sonuç).** Birim (Foundation-only model): `stat.call` güncellemeleri → ekran durumu; süre sayacı `since`'ten; numara biçimlendirme; geçersiz giriş reddi. Cihaz: banner'dan Cevapla/Reddet ve panelden Kapat telefonda çalışır; telefon çevrimdışıyken arayüz devre dışı.

**Bitti ölçütü.** Mac'ten tam arama deneyimi var.

### [ ] 7.8 Yedek yol (koşullu)

**Koşul.** Yalnız 7.1'de bildirim aksiyonları One UI'da çalışmıyorsa uygulanır.

**Yapılacaklar.** `TelecomManager.acceptRingingCall()` / `endCall()` + `ANSWER_PHONE_CALLS` (`endCall()` API 29'dan beri deprecated; One UI'da test edilir). Neden CallScreening değil: `ROLE_CALL_SCREENING` tek sahiplidir; almak kullanıcının mevcut spam engelleyicisini devre dışı bırakır, bu yüzden kullanılmaz.

**Testler (beklenen sonuç).** Cihaz: Mac'ten cevaplama ve kapatma çalışır; izin istemi yalnız bu yola düşülünce çıkar.

**Bitti ölçütü.** Bildirim yolu çalışmazsa da cevaplama/kapatma var (koşul sağlanmadıysa bu aşama plandan silinmiştir).

### [ ] 7.9 Dokümantasyon

**Yapılacaklar.** `mobile/CLAUDE.md` (arama dalı, `get/setCallForwarding`, izinler), `mac/CLAUDE.md` (`Calls/`), kök `CLAUDE.md` (cmd iki yönlü kullanım + `stat.call`), `TECHNICAL.md` (arama mesajları), `protocol-vectors/README.md`, `RoadMap.md` ("Make Call from Mac" maddesi).

**Testler (beklenen sonuç).** Atıflar gerçek; RoadMap durumu yansıtıyor.

**Bitti ölçütü.** Dokümanlar kodla uyumlu.

### [ ] 7.10 Faz 7 genel testi

**Beklenen sonuç.** Tüm bileşen testleri geçer; **telefon mobil veride, Mac başka bir ağdayken (relay)** Mac'ten arama başlatılır, gelen arama Mac'te arayan adıyla görünür, cevaplama ve kapatma çalışır; aynı testler LAN-direct'te de geçer; arama aynalama kapalıyken hiçbir arama verisi gitmez; çift banner yok; mevcut özellikler regresyonsuz.

---

## Riskler ve bağımlılıklar

En büyük teknik risk Mac tarafındaki Network.framework QUIC'in quinn ile uyumu ve kalıcı kimlik üretimi; ikisi de Faz 0'da önden denenir. Hibrit modelin kalıcı bedeli, uzun vadede iki protokolün birlikte yaşamasıdır.

| Risk | Etki | Önlem |
|---|---|---|
| Uzun vadede iki protokol (WS kontrol + QUIC veri) | Bakım yükü, iki yerde hata ayıklama | QUIC yalnız veri taşır, kontrol tek yerde kalır; QUIC iyi çalışırsa kontrol düzlemini sonradan taşımak mümkün |
| Network.framework ↔ quinn interop, Swift'te DATAGRAM hatası veya kalıcı kimlik üretimi sorunlu | Mac'te bağımlılıksız yol kapanır | Faz 0 kapıları; ses için Faz 4'teki yedek taşıma (4.6), interop için Mac'te quinn + uniffi. **Faz 0'da doğrulandı (0.12): interop, DATAGRAM ve kalıcı kimlik geçti, quinn + uniffi gerekmedi** |
| System Extension profili / entitlement alınamaz | Faz 5a yapılamaz | Faz 0'da doğrula; diğer fazlar etkilenmez. **Faz 0'da doğrulandı (0.11): profil alındı, uzantı kuruldu ve kamera listelendi** |
| Popüler uygulamalar ses yakalamayı kapatır | Faz 4 değeri düşer | Faz 0 testi; desteklenen uygulamalar listesi. **Gerçekleşti (0.9): Spotify yakalanamıyor; 4.9'da opt-out uyarısı** |
| One UI arama bildirimi beklenen aksiyonları taşımaz | Mac'ten cevaplama/kapatma olmaz | 7.1 ön doğrulama; TelecomManager yedek yolu (7.8) |
| One UI servisi öldürür (issue #29–#31) | Mac'ten başlatılan oturum isteği ulaşmaz | Mevcut ExitReasons tanılaması; kalıcı çözüm roadmap'teki FCM push-wake (tüm özellikler için) |
| Wi-Fi istemci izolasyonu (okul, otel) | LAN-direct zaten çalışmaz, QUIC de | Relay'de dosya WS yolundan gider; medya özellikleri "aynı Wi-Fi gerekli" der |
| Android sürüm güncellemeleri MediaProjection / FGS kurallarını sıkılaştırır | Akışlar bozulur | Her One UI güncellemesinde Faz 3–5 regresyon listesi |

**Onaylanan plan kararları (2026-11-14, kullanıcı onayı).** (1) `q.accept` eylemi eklendi; Mac'ten istenen oturumlarda telefon kabulü bununla bildirilir (1.3, 3.2). (2) Dosya bidi stream'i de `0x01` tip varint'iyle başlar (2.2; referanstaki "Kanallar" buna göre). (3) Arama rehber ve son arama yanıtları telefon → Mac `cmd` olarak taşınır (7.2). (4) Plandaki sayısal eşikler (0.5, 0.7, 0.8, 0.10; 4.3, 4.8, 6.2; 3.2'deki 60 sn bekleme) onaylandı; ölçümler sapmayı gerektirirse yalnız kullanıcı onayıyla değişir ve ilgili aşama yeniden yazılır. (5) 0.3 bulguları (Network.framework): geçersiz token ve oturum sonlandırma protokol içinde taşınır, Mac'in başlattığı stream'lerdeki boş çerçeve stream'i alıcıda yok sayılır (1.6, 1.7, 2.2, 2.3, 3.2). (6) 0.5 bulgusu (Network.framework): yeni stream kredisi kendiliğinden verilmez (başlangıç 100'de 100'üncü, 2⁶⁰'da 4096'ncı stream'de gönderici tıkanır); alıcı `localMaxStreamsUnidirectional`'ı tamamlanan sayıya göre yükseltir, gönderici `open_uni()`'yi zaman aşımıyla sarar (1.6 madde 8, 3.4 madde 6, 4.5 (0.12'de silindi); onay 2026-11-15). (7) 0.6 bulguları (Network.framework ve quinn): Mac'in başlattığı stream'lerde FIN, veri taşıyan `.finalMessage` ile değil ayrı boş bir final mesajla verilir (2.5 madde 3); dosya akışlarında quinn parçaları ≥ 1 MiB toplanıp tek seferde yazılır/hash'lenir, medya akışlarında toplanmaz (1.7 madde 7, 2.3 madde 7; onay 2026-11-15). (8) 0.7 bulguları: Mac → telefon dosya hızı sabit bir yüzdeyle değil, video gecikmesinden beslenen uyumlu bir denetleyiciyle (`DelayRateController`, hız tabanı 2 MB/sn) yönetilir; 2.5 madde 5 ve 6.1 buna göre yeniden yazıldı (onay 2026-11-18). (9) 0.10 bulguları: Android'de QUIC dosyası doğrudan MediaStore `IS_PENDING=1` girdisine yazılır (yerel yazmanın %93'ü), bitiş kopyası ve 2× alan rezervasyonu kalktı, boş alan kuralı `size − have` + 64 MiB; `DATE_EXPIRES` bu cihazda ayarlanamaz/yenilenemez (sabit 7 gün), bu yüzden 6 saatlik saklama uygulamanın kendi kuralıdır ve terk edilmiş bekleyen girdileri uygulama temizler; 2.3 ve 2.7 buna göre yeniden yazıldı (onay 2026-11-19). (10) 0.12 kapı değerlendirmesi: DATAGRAM geçti ve ~110 stream/sn telefonda kaldı → ses yolu DATAGRAM, 4.5 (kısa uni stream) silindi (numara korundu), 4.6 (UDP soketi) yalnız 4.4'ün ses + video birlikte yük testi kalırsa; s-60 geçti → 3.4'teki tek akışlı yedek silindi; Camera Extension geçti → Faz 5 donmuyor; Spotify yakalanamıyor → 4.9/4.11 kabul testleri uyarlandı; 0.8 bulguları (`max-fps-to-encoder` float, monotonik saat, repeat-previous ~1,2 sn, HEVC açık) 3.3/3.4/3.6/4.1'e, 0.10 bulguları 2.6 (Android), 0.11 bulguları 5.3/5.4'e işlendi (onay 2026-11-19).

Yeni bir belirsizlik çıkarsa bu bölümün altına "Açık plan netleştirmeleri" başlığıyla eklenir; onaylanmadan ilgili aşamaya başlanmaz.

**Açık soru.** Developer ID sertifikasının güncel durumu: TECHNICAL.md sürümlerin imzalı ve notarize olduğunu söylüyor; farklıysa Faz 5'in ilk işi bu olur.

## Açık plan netleştirmeleri

1. **[ÇÖZÜLDÜ, 0.12, kullanıcı onaylı 2026-11-19: 2.6'nın Android maddeleri yeniden yazıldı.]** ~~2.6 (Android) kararlardan sonra yeniden okunmalı — onaylanmadan 2.6'ya başlanmaz (2026-11-19, 0.10 sonrası).~~ 2.3/2.7 Android'de yarım dosyayı `<id>.qpart` yerine MediaStore bekleyen girdisi + `PendingJournal` kaydı yaptı. 2.6'nın şu Android maddeleri buna göre yorumlanmaya muhtaç: madde 2 (açılışta `.qpart` taraması, boyut = dosya uzunluğu, son yazma = `mtime`: Android'de kayıt defteri taranır, boyut `statSize`, son etkinlik kayıt alanıdır), madde 4 (resume noktası 640 KiB'a yuvarlanıp dosya kısaltılır: Android'de MediaStore fd'sinde `truncate` ölçülmediği için kısaltma yerine üzerine yazma; QUIC `have` zaten 1 MiB'a aşağı yuvarlanır), madde 5–6 (süre ve "sessizce silinmez": süre artık `DATE_EXPIRES`'ta değil kayıt defterinde, temizleyici 2.3 madde 6). Mac tarafı değişmedi. Önerilen düzeltme 2.6 başlamadan önce kullanıcıya sunulacak.


2. **[ÇÖZÜLDÜ, 2026-11-30, kullanıcı onaylı: 2.5 yeniden yazıldı; oturum politikası (A) 'istek üzerine aç, 30 sn idle'da kapat' olarak onaylandı.]** 2.5'in mevcut metni gerçek göndericiyi tarif ediyor ama kodu okuyunca şu boşluklar çıktı; önerilen tamamlama (2.5'in "Yapılacaklar"ına eklenir, kapsamı değiştirmez):
   - **A. Oturum yaşam döngüsü (metinde yok).** Bugün üretimde `kind:"file"` oturumu açan kod yok (yalnız debug `echo` ve 2.3/2.4 test düzenekleri var). Öneri: (1) `file`, Mac `supportedKinds`'e ve Android `autoAcceptKinds`'e girer (kullanıcı onayı gerekmez: dosyayı kullanıcı zaten gönderdi); (2) gönderen taraf oturum yoksa `q.req {kind:"file"}` ister (Mac → telefon: `request(.file)`; telefon → Mac: `q.req`), `q.offer` ile bağlanılır, açılış için en çok 10 sn beklenir; (3) transfer sürerken oturum `touch` ile idle sayılmaz, son transferden 30 sn sonra mevcut idle kuralıyla kendiliğinden kapanır (sonraki gönderim yeniden açar, ~1–2 sn); (4) oturum meşgulse (`busy`: başka tür oturum) ya da açılamazsa: ≤ 1 GiB dosya WS yoluna düşer, daha büyük dosya açık hata cümlesiyle başarısız olur.
   - **B. Rust çekirdek.** `Command::SendFile{key, header, source}`; `source` fd'den açılan `tokio::fs::File`; `have` kadar atlama: **seek edilebiliyorsa `seek`, edilemiyorsa (boru, bazı sağlayıcılar) okuyarak at** (2.5 metni yalnız "seek" diyordu; geri uyumlu genişletme). `Event::FileProgress{key, done}` (≥ 1 MiB ya da 250 ms'de bir) ve `Event::FileSent{key, outcome}`; `Client::cancel_file(key)` akışı reset eder (alıcı `.qpart`'ı/bekleyen girdiyi korur, resume mümkün kalır). JNI: `nativeSendFile` (fd `detachFd` ile verilir, Rust kapatır; çağrı başarısızsa Kotlin kapatır: 2.3'teki `decide` kuralının aynısı), `nativeCancelFile`, `onFileProgress`, `onFileSent`. 2.4'ün debug `send_test_file`'ı aynı görev üzerine oturur (kaynak `PatternReader`).
   - **C. Android.** `SendItem`'a `openFd: (() -> ParcelFileDescriptor)?` (URI: `openFileDescriptor("r")`; hazırlanmış dosya: `ParcelFileDescriptor.open`); olmayan öğe WS'te kalır. `quic/QuicFileSender.kt` (saf kurallar: id doğrulama, sonuç/hata → mevcut kullanıcı cümleleri, ilerleme baytı → 640 KiB'lık "chunk" sayısı, böylece bildirim/`FileHistory`/iptal kodu değişmez). `sendAsFile` içinde yol dalı (`FileTransportChoice.choose` o an). `MAX_TRANSFER_BYTES` denetimi (`sendAsFile`, `ShareActivity`, `FolderWalker`) yalnız WS yolunda geçerli kalır; QUIC yolunda boyut sınırı yoktur.
   - **D. Mac.** `Quic/QuicFileSender.swift`: 2.3'teki `#if DEBUG` `pushTestFile`/`pushPump`/`readMessage`'ın üretim hâli (DEBUG dışına çıkar; kaynak `FileHandle`, 1 MiB blok, ≤ 4 uçuşta, FIN ayrı boş `.finalMessage`). `FileSender.sendOne` başında yol dalı; ilerleme `contentProcessed` bayt toplamı (alıcıdan `ok` gelene kadar `size − 1` ile sınırlı: çubuk bitmeden %100 göstermez); iptal akışı kapatır. Hız sınırı: spike'taki `TokenBucket` (`archive/quic-faz0:spikes/quic/mac-server/main.swift:290`) `Quic/TokenBucket.swift` olarak, birim testiyle taşınır; varsayılan sınırsız. `FileBatchPlanner`'ın 1 GiB reddi kalkar (karar gönderim anında, `choose` ile); `.waitForLan`/`.tooLarge` 2.5'te açık hata cümlesiyle biter ("LAN bekleniyor" davranışı 2.8'in). `FileTransportChoice.quicFilesServed = true`, `effective` kalkar.
   - **E. Ek testler.** Rust: süreç içi `send_file` (fd kaynağı: seek'li ve seek'siz) ↔ `receive_file`, iptal sonrası alıcıda parça korunur. Kotlin: `QuicFileSender` kuralları (JVM). Swift: `TokenBucket` (`setRate` önce birikmiş jetonu eski hızla işler), `QuicFileSender` ↔ Rust alıcı localhost (`echo_client`/`session_client`'a `recv` senaryosu): 64 MiB bayt bayt eşit, FIN gelir, tamamlanma bildirimi alınır. Cihaz (2.5 metnindekilere ek): her yönde `kill -9` ile resume; transfer ortasında LAN düşünce transfer açık hatayla biter ve Files geçmişinden devam ettirilebilir (WS'e geçiş 2.7'nin).

3. **[ÇÖZÜLDÜ, 2026-12-01, kullanıcı onaylı: seçenek 1, 2.6 daraltıldı, yarım dosyaları gösterme/temizleme 2.9'a taşındı.]** 2.6 koddan okununca maddelerinin çoğunun 2.3/2.4'te yapıldığı görüldü; plan metni bunu henüz yansıtmıyor. **Zaten var (cihazda denendi):** (1) QUIC yarım dosyası kalıcı ve yeniden başlatmayı atlatıyor: Mac `~/Library/Application Support/LinkToMac/inbox/<id>.qpart` (yedekleme dışı), Android MediaStore bekleyen girdisi + `PendingJournal`; `macfileresume`, `fileresume`, `send2macresume`, `send2phoneresume` uygulamayı `kill -9` ile öldürüp aynı dosyayı yeniden göndererek kaldığı yerden sürdüğünü gösterdi (1 GB, SHA-256 eşit). (2) 6 saatlik süre: Mac `QuicFileInbox.purge()` açılışta (`QuicService.init`), Android `QuicFileReceiver.sweep()` servis açılışında ve her kesin başarısızlıktan sonra uygular. (3) WS yarım dosyası değişmedi (Mac `FileInbox` 10 dk bellek + açılışta 1 saatlik temp temizliği, Android `FileInbox` aynı). (4) QUIC `have` zaten 1 MiB'a aşağı yuvarlanıyor; Mac `truncate` ediyor, Android kısaltmıyor. **Gerçekten eksik olanlar:** (a) Mac `purge()` yalnız `pathExtension == "qpart"` bakıyor, `^[0-9a-f]{8}\.qpart$` kalıbını doğrulamıyor, kalan yarım dosyaları liste olarak vermiyor ("tarama" yok); (b) madde 6: yarım dosyaları kullanıcıya göstermek ve Files ekranından temizlettirmek için **hiçbir yüzey yok** (Mac'te `.qpart` yalnız `id` taşır: özgün ad ve toplam boyut kayıtlı değil; Android'de `PendingJournal` ad ve boyutu tutuyor ama JS'e açan bir liste/temizleme çağrısı yok); (c) transfer başına süre alanı (madde 1/5) ancak WS ve QUIC yarım dosyaları tek `PartialStore`'da birleşince anlamlı: bugün iki depo ayrı ve her birinin kendi süresi var (WS 10 dk, QUIC 6 saat); bu birleşme 2.7'nin işi. **Öneri (seçenek 1):** 2.6'yı daralt: Mac'te kalıp doğrulamalı `scan()` (süresi dolanı siler, kalanı `[Partial{id,size,lastWrite}]` olarak döndürür, kalıba uymayan dosyaya dokunmaz) ve Android karşılığı için `PendingJournal.all()` + satır doğrulamasından aynı biçimde bir liste; testler; 3 GB'lık cihaz testi (Android `am kill` ve Mac öldürme). Madde 6'nın **kullanıcıya görünen** kısmı (yarım dosyaları Files'ta gösterme, temizleme, ad/boyut için Mac'te `<id>.json` yan dosyası) 2.9'a taşınır, çünkü 2.9 zaten Files geçmişi ve bildirimle ilgilenir; 2.6'da "yarım dosyalar sessizce silinmez" kuralı şöyle kalır: yalnız 6 saatlik süre dolunca silinir ve silinen sayısı fixed-word log satırıyla yazılır. **Seçenek 2:** madde 6'yı 2.6'da tam yap (Mac yan dosyası, Mac Files sayfasında "Incomplete" satırları + Clear, Android'de JS'e liste/temizleme köprüsü ve Files ekranında satırlar). **Seçenek 3:** madde 6'yı hiç yapma (yalnız süre kuralı).

4. **[ÇÖZÜLDÜ, 2026-12-02, kullanıcı onaylı: seçenek 1 (alıcılar + otomatik düşüş), WS → QUIC yarıda yükseltme yok; 2.7 buna göre yeniden yazıldı.]** 2.7 koddan okununca: plan metni yalnız **alıcı depolarının** birleşmesini tarif ediyor, ama 2.8 ("1 GiB'a kadar dosya WS'den devam eder (2.7)") ve 2.7'nin kendi cihaz testi ("QUIC ile başlar, Wi-Fi → mobil veri geçişinde relay'den biter") **göndericinin yol değiştirmesini** de varsayıyor; bugün hiçbir gönderici bunu yapmıyor. **Bulgular:** (1) WS alıcıları belleğe dayalı: Mac `FileInbox` (`@MainActor`, `seen`/`contiguous` kümeleri, rastgele UUID adlı temp dosya `temporaryDirectory/LinkToMac-inbox`), Android `FileInbox.kt` (`cacheDir` altında `in-<id>`, aynı kümeler); `have` = ardışık chunk sayısı. (2) QUIC alıcıları diskteki gerçeğe dayalı: Mac `<id>.qpart`, Android MediaStore bekleyen satırı + `PendingJournal`. Devir demek: WS → QUIC için WS'in `seen` kümesi dosya uzunluğundan, QUIC → WS için dosya WS'in konum kuralıyla (`seq × 640 KiB`) açılıp `seen`/`contiguous` kümelerinin dosyadan kurulması; her iki platformda iki yön = dört bağdaştırıcı. Android'de WS ile biten QUIC yarım dosyası **kopyalanmadan** yayımlanmalı (`IS_PENDING=0`), bu yüzden WS tamamlanma yolu yeni bir "zaten MediaStore'da" biçimi ister. (3) Göndericiler yol değiştirmiyor: Mac `FileSender.sendOne` yolu dosya başına bir kez seçer ve QUIC kopunca `failed(fatal)` döner; Android `sendAsFile` aynı (`Broke → MAC_STOPPED`). **Önerilen kapsam (seçenek 1):** (A) saf formüller + iki platformda aynı vektörler (`cross_resume` bölümü: WS → QUIC `have_bytes = have_chunks × 640 KiB`, QUIC → WS `have_chunks = floor(have_bytes / 640 KiB)`, sınırlar 0, tam chunk, ±1, 1 GiB); (B) alıcıların iki yönlü devri, iki platformda (WS'in yarım dosyası QUIC `have` isteğinde devralınır; QUIC yarım dosyası WS chunk'ıyla devam eder, Android'de kopyasız yayım); (C) göndericide **otomatik düşüş**: QUIC bir dosyanın ortasında kopar ve `FileTransportChoice` artık `.ws` diyorsa (≤ 1 GiB, link relay'e geçti) gönderici aynı dosyayı **WS ile `have`'ten** sürdürür (kullanıcı hiçbir şey yapmaz; hata ve "Lost the connection" yok); `.waitForLan`/`.tooLarge` 2.8'in işi, bu aşamada bugünkü açık hata cümlesi kalır. **WS → QUIC yönünde yarıda yükseltme yok:** WS ile başlayan dosya WS ile biter; LAN dönünce aynı dosya yeniden gönderilirse (Files'tan yeniden dene ya da 2.8'in otomatik denemesi) QUIC kaldığı yerden sürer. Cihaz: 500 MB QUIC ile başlar, telefon Wi-Fi → mobil veri, dosya relay'den kendiliğinden biter, SHA-256 eşit; tersi: relay'de WS ile başlayan dosya kesilir, LAN dönünce aynı dosya QUIC ile sürer, SHA-256 eşit. **Seçenek 2:** yalnız alıcılar (A + B); düşüşü kullanıcı Files'tan yeniden dene ile yapar (otomatik düşüş yok). **Seçenek 3:** (A + B + C) ve ayrıca WS → QUIC yarıda yükseltme (göndericinin her chunk'ta yolu yeniden seçmesi): çok daha büyük, WS sender döngüsüne ve ack penceresine dokunur.
