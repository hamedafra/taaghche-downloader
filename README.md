<h1 align="center">
  پلاگین طاقچه برای KOReader<br>
  Taaghche Plugin for KOReader
</h1>

<p align="center">
  <a href="https://github.com/hamedafra/taaghche-downloader/releases/latest"><img src="https://img.shields.io/github/v/release/hamedafra/taaghche-downloader?style=flat-square&label=version" alt="Latest release"></a>
  <a href="https://github.com/hamedafra/taaghche-downloader/releases"><img src="https://img.shields.io/github/downloads/hamedafra/taaghche-downloader/total?style=flat-square&label=downloads" alt="Downloads"></a>
  <img src="https://img.shields.io/badge/KOReader-Plugin-2E7D32?style=flat-square" alt="KOReader Plugin">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/hamedafra/taaghche-downloader?style=flat-square&label=license" alt="MIT License"></a>
</p>

<p align="center">
  <a href="#فارسی">فارسی</a> · <a href="#english">English</a>
</p>

| | |
|---|---|
| ![جستجو با کیبورد فارسی در پلاگین طاقچه برای KOReader](screenshots/01-search.png) | ![نتایج جستجو با جلد و صفحه‌بندی در KOReader](screenshots/02-results.png) |
| ![صفحه‌ی مشخصات کتاب طاقچه و گزینه‌های دریافت](screenshots/03-book.png) | ![مرور دسته‌های طاقچه در KOReader](screenshots/04-browse.png) |

---

<div dir="rtl">

## فارسی

**پلاگین طاقچه برای KOReader** یک پلاگین غیررسمی برای جستجو، مرور و دانلود کتاب‌های [طاقچه](https://taaghche.com) (با فرمت **EPUB** و **PDF**) مستقیم از داخل **KOReader** است.

این پلاگین روی همه‌ی دستگاه‌هایی که KOReader اجرا می‌کنند — از جمله **Kindle**، **Kobo**، **PocketBook**، **اندروید** و **لینوکس** — کار می‌کند. برای دانلود کتاب‌ها کافی است با **حساب طاقچه‌ی خودتان** وارد شوید.

### امکانات

- **جستجو با کیبورد فارسی:** جستجو بر اساس عنوان، نویسنده یا موضوع با ۶ حالت مرتب‌سازی (مرتبط‌ترین، پرفروش‌ترین، کوتاه‌ترین، ارزان‌ترین، جدیدترین و محبوب‌ترین) و بارگذاری خودکار صفحه‌های بعدی.
- **مرور دسته‌ها:** دسترسی سریع به **کتاب‌های تازه**، **کتاب‌های الکترونیکی**، **بی‌نهایت به پیشنهاد سردبیر** و **کتاب‌های رایگان** با امکان تغییر ترتیب نمایش.
- **کتاب‌های من:** دسترسی به کتابخانه‌ی شخصی شما در طاقچه در چهار بخش **کتاب‌های الکترونیکی**، **کتاب‌های صوتی**، **نشان‌شده‌ها** و **اشتراک بی‌نهایت**.
- **صفحه‌ی کامل مشخصات کتاب:** نمایش جلد، توضیحات، قیمت و تخفیف، ناشر، سال نشر، تعداد صفحه، امتیاز، فرمت، حجم فایل و ISBN. با لمس نام نویسنده آثار او جستجو می‌شود، با لمس ISBN در کلیپ‌بورد کپی می‌شود و با لمس جلد، تصویر آن تمام‌صفحه باز می‌شود.
- **دانلود مستقیم کتاب‌های خریداری‌شده و بی‌نهایت:** دریافت کتاب‌های خریداری‌شده و کتاب‌های اشتراک **بی‌نهایت** با نوار پیشرفت و امکان لغو دانلود. اگر کتابی را هنوز نخریده‌اید، لینک خرید آن نمایش داده می‌شود تا کپی کنید.
- **افزودن خودکار جلد به فایل EPUB:** فایل‌های EPUB طاقچه به‌طور پیش‌فرض بدون تصویر جلد هستند؛ پلاگین به‌صورت خودکار جلد کتاب را داخل فایل قرار می‌دهد تا در فهرست کتاب‌ها و صفحه‌ی خواب (Sleep Screen) نمایش داده شود (قابل خاموش کردن در تنظیمات).
- **تنظیمات کاربردی:** انتخاب پوشه‌ی دانلود با مرورگر فایل داخلی KOReader، تعیین تعداد کتاب در هر صفحه، نمایش یا مخفی کردن جلد، پرسیدن قبل از باز کردن کتاب و پاک‌سازی حافظه‌ی نهان (Cache).
- **سازگار با همه‌ی دستگاه‌ها:** پشتیبانی از صفحات لمسی و دستگاه‌های دکمه‌دار (D-Pad) و بدون نیاز به ابزار یا کتابخانه‌ی جانبی (در صورت نبود `libcrypto` از پیاده‌سازی داخلی Lua استفاده می‌کند).

### نصب

1. آخرین نسخه (`taaghche.koplugin-*.zip`) را از صفحه‌ی **[Releases](https://github.com/hamedafra/taaghche-downloader/releases/latest)** دانلود کنید.
2. فایل فشرده را unzip کنید و پوشه‌ی `taaghche.koplugin` را در پوشه‌ی `koreader/plugins` دستگاه خود کپی کنید.

   | دستگاه | مسیر معمول پوشه‌ی پلاگین‌ها |
   |---|---|
   | **Kindle** | `/mnt/us/koreader/plugins/` |
   | **Kobo** | `.adds/koreader/plugins/` |
   | **Android** | `/sdcard/koreader/plugins/` |
   | **PocketBook** | `applications/koreader/plugins/` |
   | **Linux / macOS** | `~/.config/koreader/plugins/` |

3. **KOReader** را ریستارت کنید (ببندید و دوباره باز کنید).
4. در صفحه‌ی مرورگر فایل (File Browser)، از منوی بالا به بخش **جستجو (آیکون ذره‌بین)** بروید و گزینه‌ی **طاقچه** را انتخاب کنید:

<p align="center">
  <img src="screenshots/05-menu.png" width="380" alt="گزینه‌ی طاقچه در منوی جستجوی KOReader">
</p>

### ورود به حساب کاربری

برای جستجو و مرور دسته‌ها نیازی به ورود نیست. برای دسترسی به **کتاب‌های من** و **دانلود کتاب‌ها**، یک بار از مسیر **طاقچه ← ورود به طاقچه** با شماره موبایل یا ایمیل و رمز عبور حساب طاقچه‌ی خودتان وارد شوید.

> اطلاعات ورود فقط به‌صورت محلی روی خود دستگاه شما (در پوشه‌ی تنظیمات KOReader) ذخیره می‌شود و به هیچ سرور دیگری ارسال نمی‌شود.

### پرسش‌های رایج

<details>
<summary><b>چرا گزینه‌ی «طاقچه» در منوی KOReader دیده نمی‌شود؟</b></summary>

- منوی طاقچه فقط در **مرورگر فایل (File Browser)** نمایش داده می‌شود و وقتی داخل یک کتاب هستید در منو نیست.
- مطمئن شوید پوشه‌ی پلاگین یک لایه اضافه نداشته باشد؛ فایل `main.lua` باید دقیقاً در مسیر `koreader/plugins/taaghche.koplugin/main.lua` باشد.
</details>

<details>
<summary><b>کتاب‌های دانلودشده کجا ذخیره می‌شوند؟</b></summary>

به‌طور پیش‌فرض در پوشه‌ی `downloads/taaghche` در حافظه‌ی دستگاه ذخیره می‌شوند. از مسیر **طاقچه ← تنظیمات ← پوشه‌ی دانلودها** می‌توانید هر پوشه‌ی دیگری را انتخاب کنید.
</details>

<details>
<summary><b>آیا کتاب‌های پولی را رایگان دانلود می‌کند؟</b></summary>

خیر. این پلاگین به حساب شخصی خودتان در طاقچه وصل می‌شود؛ بنابراین فقط کتاب‌هایی را دانلود می‌کند که **خریداری کرده‌اید**، در **اشتراک بی‌نهایت** شما قرار دارند یا **رایگان** هستند.
</details>

<details>
<summary><b>آیا کتاب‌های صوتی یا نمونه‌ی رایگان کار می‌کنند؟</b></summary>

کتاب‌های صوتی در «کتاب‌های من» و صفحه‌ی کتاب نمایش داده می‌شوند، اما KOReader مخصوص مطالعه‌ی کتاب‌های متنی (EPUB و PDF) است. دانلود برخی نمونه‌های رایگان نیز در حال حاضر محدودیت دارد (جزئیات بیشتر در `HACKING.md`).
</details>

<details>
<summary><b>چطور به نسخه‌ی جدید آپدیت کنم؟</b></summary>

نسخه‌ی جدید را دانلود و unzip کنید، پوشه‌ی `taaghche.koplugin` را جایگزین پوشه‌ی قبلی در `koreader/plugins` کنید و KOReader را ریستارت کنید. تنظیمات و اطلاعات ورود شما حفظ می‌شود.
</details>

### توضیحات فنی

برای آشنایی با جزئیات فنی، روند دانلود و رمزگشایی و هارنس‌های تست، فایل **[HACKING.md](HACKING.md)** را ببینید.

</div>

---

## English

**Taaghche Plugin for KOReader** is an unofficial plugin that lets you search, browse, and download Persian e-books (**EPUB** & **PDF**) from [Taaghche](https://taaghche.com) directly inside **KOReader**.

It works on any device running KOReader — including **Kindle**, **Kobo**, **PocketBook**, **Android**, and **Linux** — using your own Taaghche account.

### Features

- **Search with Persian keyboard:** Search by title, author, or topic with 6 sort options and automatic pagination.
- **Browse sections:** Quick access to New Releases, E-books, Editor's Picks (Infinity), and Free Books, with configurable sort order.
- **My Library:** View your personal Taaghche library across all four tabs: E-books, Audiobooks, Bookmarked, and Infinity subscription books.
- **Rich book details:** Cover art, full description, pricing & discounts, publisher, page count, rating, format, file size, and ISBN. Tap the author to search their books, tap ISBN to copy, or tap the cover to view it full screen.
- **Direct download for owned & Infinity books:** Download purchased and Taaghche Infinity books directly to your device with a progress bar and cancellation support. Unowned books provide the purchase URL to copy.
- **Automatic EPUB cover embedding:** Taaghche EPUB files ship without cover images; the plugin automatically embeds the book cover into the EPUB so it displays properly in KOReader's file browser and sleep screen (can be toggled in settings).
- **Self-contained & device-agnostic:** Supports both touch and D-Pad devices, with a pure-Lua cryptographic fallback when `libcrypto` is unavailable.

### Installation

1. Download the latest `taaghche.koplugin-*.zip` from the **[Releases page](https://github.com/hamedafra/taaghche-downloader/releases/latest)**.
2. Unzip it and copy the `taaghche.koplugin` folder into your device's `koreader/plugins` directory:

   | Device | Typical `plugins` path |
   |---|---|
   | **Kindle** | `/mnt/us/koreader/plugins/` |
   | **Kobo** | `.adds/koreader/plugins/` |
   | **Android** | `/sdcard/koreader/plugins/` |
   | **PocketBook** | `applications/koreader/plugins/` |
   | **Linux / macOS** | `~/.config/koreader/plugins/` |

3. Restart **KOReader**.
4. From KOReader's **File Browser**, open the top menu → **Search (magnifying glass icon)** → **طاقچه** (Taaghche).
5. To view your library or download books, sign in once via **طاقچه → ورود به طاقچه** with your Taaghche phone number/email and password (stored locally on your device only).

### Technical Details

See **[HACKING.md](HACKING.md)** for architecture notes, decryption flow, and test harnesses.

---

<sub>Licensed under the [MIT License](LICENSE). This is an unofficial personal project and is not affiliated with, endorsed by, or sponsored by Taaghche.</sub>
