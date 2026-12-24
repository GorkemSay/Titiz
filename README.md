<p align="center">
  <img src="assets/titiz-logo.png" alt="Titiz Logo" width="156" />
</p>

# Titiz

> **English Overview:** **Titiz** is an open-source, 100% offline, deterministic macOS menu bar utility built for people who write Turkish on an English keyboard. It restores missing Turkish diacritics (`ç, ğ, ı, İ, ö, ş, ü`) and fixes high-confidence Turkish spelling and punctuation mistakes locally with zero cloud calls, zero API keys, and zero generative rewriting. Titiz prioritizes **precision strictly over recall** ("never break what is already correct"), protecting proper nouns, brand names, code identifiers, and English technical terms out of the box.

---

## Uygulama Amacı

**Titiz**, İngilizce (QWERTY) klavyeyle Türkçe yazarken eksik kalan Türkçe karakterleri (`ç, ğ, ı, İ, ö, ş, ü`) ve sık yapılan açık yazım/noktalama hatalarını **tamamen çevrimdışı**, **deterministik** ve **milisaniyeler içinde** düzelten yerel bir macOS menü çubuğu uygulamasıdır.

Menü çubuğundan açıp metni yapıştırın (`⌘V`), **"Düzelt"** (`⌘↩`) düğmesine basın ve sonucu kopyalayın (`⌘⇧C`):

- **Örnek:**
  - **Girdi:** `Dune Part Three 18 Aralik'ta cikiyor ama ayni gun gitsem mi bilemedim ne dersin?`
  - **Çıktı:** `Dune Part Three 18 Aralık'ta çıkıyor ama aynı gün gitsem mi bilemedim ne dersin?`
  - *(`Dune Part Three` film başlığı ve `18` korunur; `Aralik'ta → Aralık'ta`, `cikiyor → çıkıyor`, `ayni → aynı` ve bağlama bağlı `gun → gün` düzeltilir, doğru yazılmış `gitsem mi` olduğu gibi bırakılır.)*

---

## Ekran Görüntüleri

| Giriş Menüsü | Ayarlar |
| :---: | :---: |
| <img src="assets/screenshot-main.png" alt="Titiz Giriş Menüsü" width="440" /> | <img src="assets/screenshot-settings.png" alt="Titiz Ayarlar ve Kişisel Sözlük" width="440" /> |

---

## Neden Titiz?

Metni baştan yazan veya internete gönderen üretken yapay zeka araçlarının ve katı sözlük denetleyicilerinin aksine Titiz, gündelik teknik/profesyonel Türkçe yazımı için tasarlanmıştır:

- **"Doğru Olanı Bozmama" Garantisi:** Hassasiyeti (precision) her zaman kapsamın (recall) önünde tutar. Belirsiz sözcüklerde tahmin yürütmez; özgün hâlini korur ve olası alternatifleri tıklanabilir öneri olarak sunar. Üsluba, kip veya cümle yapısına asla müdahale etmez (`Gönder` hiçbir zaman `gönderin` yapılmaz).
- **%100 Çevrimdışı ve Anlık Hız:** Hesap, API anahtarı, telemetri veya bulut çağrısı yoktur. Tüm metinler yalnızca kendi Mac'inizde işlenir (kısa metinlerde **< 1 ms**, uzun metinlerde **< 9 ms**). İsteğe bağlı sürüm kontrolü yalnızca Ayarlar içindeki **"Güncellemeleri Denetle"** düğmesine bastığınızda GitHub Releases üzerinden yapılır; Titiz kendiliğinden hiçbir şey indirmez veya kurmaz.
- **4 Katmanlı Akıllı Koruma:** URL'ler, yalın alan/dosya adları (`github.com`, `Package.swift`), dosya yolları, kod tanımlayıcıları (`TitizNSTextView`, `MaviKutu`), kısaltmalar (`API'ye`, `JSON`), İngilizce teknik terimler ve gömülü İngilizce öbekler (`driver`, `container`, `"Check for Updates"`, `Server is down`), marka/özel adlar (`Intel`, `Netflix`, `Can Bey`) ve yabancı köke gelen Türkçe ekler (`Apple'da`, `Docker'dan`, `GitHub'ta`) otomatik korunur; Türkçe özel adlar ve kesme ekleri ise (`Istanbul'dan → İstanbul'dan`, `Ankara'yi → Ankara'yı`, `Aralik'in → Aralık'ın`) güvenle onarılır.
- **Kişisel Sözlük ("Bu adı hep koru"):** Herhangi bir marka, ürün veya proje adını (`Yeni Proje X`, `MaviKutu`) seçip **"Bu adı hep koru"** diyerek anında en yüksek öncelikli koruma katmanına ekleyebilirsiniz.
- **Şeffaf TDK Gerekçesi ve Bağımsız Geri Al:** Düzenlenen her sözcüğe tıklayarak uygulanan TDK/karakter kuralını ve açıklamasını görebilir, tek tıkla **"Geri Al"** diyebilir veya son 5 düzeltmenize yerel geçmişten ulaşabilirsiniz.
- **Saf Yerel macOS Deneyimi:** Electron veya tarayıcı tabanlı ağır çerçeveler yerine Swift, AppKit ve SwiftUI (`macOS 26+` için Liquid Glass) ile yazılmıştır; menü çubuğunda hafifçe ve sessizce çalışır.

---

## Çalışma Modları

1. **`Karakter` *(Varsayılan)*:**
   - Yalnızca ASCII harflerden (`c, g, i, o, s, u`) eksik Türkçe karakterleri (`ç, ğ, ı, İ, ö, ş, ü`) **tek yönlü** olarak tamamlar (`yarin disari cikacagim → yarın dışarı çıkacağım`); bitişik belirsiz çiftlerde Viterbi bağlam çözümlemesi (`uc gun → üç gün`, `ic isleri → iç işleri`), 8+ değişken harfli uzun eklemeli sözcük onarımı (`karsilastirildiginda → karşılaştırıldığında`) ve Türkçe özel ad kesme ekleri onarımı (`Ankara'yi → Ankara'yı`, `Aralik'in → Aralık'ın`) uygular.
   - Metinde zaten bulunan Türkçe karakterleri bozmaz; büyük/küçük harf, noktalama veya sözcük ayırma yapmaz.
2. **`Yazım`:**
   - Yüksek güvenli TDK yazım ve noktalama kurallarını uygular: noktalama, ardışık boşluk ve ayraç içi boşlukları (`? ! , . ; :`, `( ek ) → (ek)`; URL, yalın alan/dosya adları `github.com`, `Package.swift`, ondalık sayı, saat, sıra sayıları `19. yüzyıl` ve kısaltmalar korunarak), `tr_TR` cümle başı büyük harf, genişletilmiş `mi/mı/mu/mü` soru eki ayrımı (ince ünlülü alıntı kökler dahil: `normal mi`, `kabul mü`), üretken kök+ek TDK düzeltmeleri (`herşeyi → her şeyi`, `farkettim → fark ettim`, `herkeze → herkese`, `haftasonu → hafta sonu`), 2 kelimelik kesin TDK birleşimleri (`bir kaç → birkaç`, `her hangi → herhangi`, `bir çok → birçok`, `hiç bir → hiçbir`) ve biçimbilimsel olarak kesin `de/da` ile `ki` bağlaç alt kümesi (`olsada → olsa da`, `gördümki → gördüm ki`, `yada → ya da`, `iyiki → iyi ki`, `oysa ki → oysaki`).
   - *Kapsam Sınırı:* Bağlama bağlı belirsiz `de/da`, `ki` ve `kar/kâr` ayrımları yanlış düzeltmeleri sıfırda tutmak için otomatik kapsam dışındadır.
3. **`Çift Mod`:**
   - `Karakter` ve `Yazım` motorlarını bir arada çalıştırır; bitişik Bucket 2 sözcük zincirlerinde çift yönlü Viterbi çözümlemesi (`uc gun → üç gün`, `ic isleri → iç işleri`), Türkçe özel ad kesme ekleri onarımı (`Ankara'yi → Ankara'yı`, `Aralik'in → Aralık'ın`), uzun eklemeli sözcük onarımı (`karsilastirildiginda → karşılaştırıldığında`) ve bitişik ASCII soru/bağlaç/TDK kalıplarında tek adımda ayırma + karakter onarımı uygular (`ciktimi → çıktı mı`, `kotumu gorunuyor? → kötü mü görünüyor?`, `herseyimiz → her şeyimiz`, `gordumki → gördüm ki`).

---

## Ölçülen Kalite ve Performans (`TitizEval`)

60 geliştirme ve regresyon vakası (`Datasets/dev_cases.json`) üzerinde `Release` derleme sonuçları:

| Ölçüt | Hedef | Ölçülen Sonuç |
| --- | --- | --- |
| Yanlış Pozitif Bozulma (Genel / Temiz Cümleler) | `<= %0,50` / `%0,00` | **`%0,00` (0/340)** / **`%0,00` (0/123)** |
| Özel Ad ve Yabancı Terim Koruması | `>= %99,00` (`Tier 1/2A: %100`) | **`%100,00` (48/48)** |
| Gerçek Hata Yakalama (`Bucket 1` / Genel) | `>= %92,00` / `>= %75,00` | **`%100,00` (70/70)** / **`%100,00` (132/132)** |
| Düzeltme Kesinliği (*Edit Precision*) | `>= %95,00` | **`%100,00` (132/132)** |
| Gecikme `p50 / p95` (273 krk. / 1.926 krk.) | `< 10 ms` / `< 25 ms` (kısa), `< 80 ms` (uzun) | **`0,772 / 0,929 ms`** · **`8,487 / 9,228 ms`** |

### `v1.1.0 → v1.2.0` Sıçraması

`v1.2.0` ile istatistiksel temel **10,5 kat** büyütüldü ve sıcak yol optimizasyonlarıyla daha büyük tabloya rağmen daha düşük gecikme elde edildi:

| Ölçüt | `v1.1.0` | `v1.2.0` |
| --- | --- | --- |
| Temiz Türkçe Derlem | 600K cümle · 8,06M token | **6,62M cümle · 84,78M token** *(7 açık kaynaklı derlem, 127K kirli cümle elendi)* |
| `tr_freq.bin` Kapasitesi | `150K` unigram / `337K` bigram (`4,18 MiB`) | **`250K` unigram / `900K` bigram (`9,87 MiB`)** |
| Genel Yakalama & Tam Eşleşme | `%99,24` (131/132) · 59/60 vaka | **`%100,00` (132/132) · 60/60 vaka** *(tüm 3 modda %100)* |
| Gecikme `p50` (Kısa / Uzun) | `1,023 ms` / `9,889 ms` | **`0,772 ms` / `8,487 ms`** *(tembel GPA + hızlı geçiş optimizasyonları)* |

---

## Kurulum ve İlk Açılış (Gatekeeper)

Ad-hoc imzalı uygulamalar ilk açılışta macOS Gatekeeper uyarısı gösterebilir:

1. [GitHub Releases](https://github.com/GorkemSay/Titiz/releases/latest) sayfasından güncel `Titiz-*-macOS.dmg` (veya `.zip`) paketini indirin.
2. Açılan paket içindeki `Titiz.app` uygulamasını **Uygulamalar (`Applications`)** klasörüne sürükleyin.
3. Uygulamayı bir kez açmayı deneyip Gatekeeper uyarı penceresini kapatın.
4. **Sistem Ayarları → Gizlilik ve Güvenlik** ekranının altındaki **"Yine de Aç"** düğmesiyle onaylayın.

**Güncelleme:** Ayarlar'da yeni bir sürüm göründüğünde **"Sürüm Sayfasını Aç"** düğmesiyle paketi indirin, Titiz'den çıkın ve yeni `Titiz.app` uygulamasını eskisinin yerine kopyalayın. Kişisel Sözlük ve geçmiş korunur.

> **macOS Sürüm Uyumluluğu:** `Package.swift` hedefi `macOS(.v14)` olarak tanımlıdır. macOS 26 ve üzerinde yerel Liquid Glass API'leri, macOS 14–15 sistemlerde `.ultraThinMaterial` / `.regularMaterial` uyumlu görsel katman kullanılır. (macOS 14–15 ortamları için çalışma zamanı uyumluluğu hedeflense de doğrudan o sürümlerde test edilene kadar doğrulanmamış kabul edilmelidir.)

---

## Mimari ve Geliştirme

Harici `.xcodeproj` gerektirmeden saf **Swift Package Manager (`Package.swift`)** ile yapılandırılmıştır:

```text
Titiz
├── Sources/TitizApp          # macOS Menü Çubuğu arayüzü (SwiftUI + AppKit odak/editör köprüsü + AppUpdater)
├── Sources/TitizCore         # Saf Swift deterministik düzeltme motoru (NFC, Tier 0–3, Karakter, Yazım, TDK)
├── Sources/CHunspell         # Gömülü C/C++ Hunspell motoru ve C köprü başlığı
├── Sources/TitizEval         # Geliştirme ve kör test seti ölçüm/gecikme CLI aracı
├── Tests/TitizCoreTests      # Birim ve regresyon test paketleri
├── Datasets/                 # Geliştirme/regresyon vakaları ve kör değerlendirme şeması
├── docs/                     # Sürüm ve çekirdek geliştirme planları (ör. v1.2.0 derlem planı)
├── assets/                   # İyonik sütun `T` macOS uygulama simgesi (`AppIcon.icns`), logo (`titiz-logo.png`) ve ekran görüntüleri
└── scripts/                  # Çevrimdışı sözlük, simge ve `Titiz.app` / `.zip` / `.dmg` paketleme betikleri
```

Gereksinimler: macOS, Xcode ve Swift 6+ (son kullanıcı paketi harici Python/Node.js gerektirmez).

```bash
git clone https://github.com/GorkemSay/Titiz.git
cd Titiz

swift build                                  # Tüm hedefleri derle
swift test                                   # Birim ve regresyon testlerini çalıştır (59/59)
swift run -c release TitizEval --enforce-gates  # Kalite ve gecikme kapılarını doğrula
swift run TitizApp                           # Geliştirme modunda menü çubuğu uygulamasını başlat
./scripts/bundle-app.sh                      # dist/ altında Titiz.app, .zip ve .dmg paketlerini üret
```

---

## Yol Haritası

- **`v1.2.0` (Tamamlandı):** 6,62M temiz cümle / 84,78M token (Leipzig 1M + Tatoeba, CC BY 4.0 & CC BY 2.0 FR) ile alan ağırlıklı `tr_freq.bin` (`250K` unigram / `900K` bigram) yenilemesi, 60/60 %100 `TitizEval` başarısı ve sıcak yol hız optimizasyonları ([docs/v1.2.0-tr-freq-plan.md](docs/v1.2.0-tr-freq-plan.md)).

---

## Lisans ve Üçüncü Taraf Bileşenler

- Titiz kaynak kodu **MIT Lisansı** ile lisanslanmıştır ([LICENSE](LICENSE)).
- Gömülü sözlükler, istatistiksel modeller ve açık veri kümelerinin lisans ve atıf bilgileri [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) dosyasında yer alır.
