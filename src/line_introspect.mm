#include "line_introspect.h"

#include "a11y_log.h"
#include "line_strings.h"

#include <QtCore/QHash>
#include <QtCore/QLocale>
#include <QtCore/QMetaObject>
#include <QtCore/QMetaProperty>
#include <QtCore/QRegularExpression>
#include <QtCore/QUrl>
#include <QtCore/QVariant>
#include <QtGui/QTextDocumentFragment>
#include <QtWidgets/QAbstractButton>
#include <QtWidgets/QLabel>
#include <QtWidgets/QLineEdit>
#include <QtWidgets/QPlainTextEdit>
#include <QtWidgets/QTextEdit>
#include <QtWidgets/QWidget>

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <stdlib.h>
#include <string.h>

#include <algorithm>
#include <mutex>

namespace line_a11y {
namespace {

// ---- Reverse-engineered layout of LINE (arm64), one entry per verified build ------------------

// The LcText* widgets are compiled into each executable that uses them: LINE itself and the call
// helper LineCall.app (same LINE build; identical code, found by comparing the helpers'
// surroundings instruction by instruction).
struct LcTextHelpers {
    const char *imageSuffix;
    uintptr_t helper1; // void *fn1(const void *this_plus_painter)
    uintptr_t helper2; // void *fn2(void *p1, bool flag)
};

struct LineLayout {
    const char *shortVersion;
    const char *build;
    LcTextHelpers line;
    LcTextHelpers call;
    ptrdiff_t lcTextPainter;
    ptrdiff_t listDelegateData; // LcModelDataObject * of the row being shown
    ptrdiff_t lcImageSource;    // LcImage: QString source
    ptrdiff_t chatMessageSenderName; // ChatMessageData: the sender's name as shown
    ptrdiff_t chatMessageReceipt;    // ChatMessageData: read receipt
    ptrdiff_t chatMessageDuration;   // ChatMessageData: a voice message's / call's length; 0 = none
};

constexpr const char *kLineImage = "/Contents/MacOS/LINE";
constexpr const char *kCallImage = "/LineCall.app/Contents/MacOS/LineCall";

constexpr LineLayout kLayouts[] = {
    { "26.5.0", "3975", { kLineImage, 0x1018e31b8, 0x1018e332c }, { kCallImage, 0x1007707c4, 0x100770938 },
      0x3f0, 0x400, 0x420, 0x418, 0x528, 0 },
    { "26.6.0", "4004", { kLineImage, 0x1018ea7f4, 0x1018ea968 }, { kCallImage, 0x100781d74, 0x100781ee8 },
      0x410, 0x420, 0x440, 0x430, 0x540, 0x418 },
    { "26.7.0", "4043", { kLineImage, 0x101b14630, 0x101b147a4 }, { kCallImage, 0x10087ccb0, 0x10087ce24 },
      0x410, 0x420, 0x440, 0x430, 0x540, 0x418 },
};

constexpr ptrdiff_t kLcTextDataOffset = 0x698;
constexpr ptrdiff_t kLcTextFullTextOffset = 0x68;
constexpr ptrdiff_t kLcTextDisplayTextOffset = 0x50;
constexpr ptrdiff_t kLcWidgetToolTipOffset = 0xc0;
// ChatMessageData QString members (see ChatMessageFields).
constexpr ptrdiff_t kChatMessageIdOffset = 0x1d8;
constexpr ptrdiff_t kChatMessageMediaOffset = 0x1f0;
constexpr ptrdiff_t kChatMessageSenderOffset = 0x280;
constexpr ptrdiff_t kChatMessageSenderImageOffset = 0x298;
constexpr ptrdiff_t kChatMessageTextOffset = 0x2e0;
constexpr ptrdiff_t kChatMessageFileNameOffset = 0x310;
constexpr ptrdiff_t kChatMessageFileSizeOffset = 0x388;
constexpr ptrdiff_t kChatMessageFileStatusOffset = 0x3a0;
constexpr ptrdiff_t kChatMessageTimeOffset = 0x3e8;

// First five instruction words of each helper, taken from the shipped binary:
//   sub sp,sp,#0x20; stp x29,x30,[sp,#0x10]; add x29,sp,#0x10; str x0,[sp,#0x8]; ...
constexpr uint32_t kHelper1Signature[] = { 0xd10083ff, 0xa9017bfd, 0x910043fd, 0xf90007e0, 0xf94007e0 };
constexpr uint32_t kHelper2Signature[] = { 0xd10083ff, 0xa9017bfd, 0x910043fd, 0xf90007e0, 0x39001fe1 };

using LcTextHelper1 = void *(*)(const void *);
using LcTextHelper2 = void *(*)(void *, bool);

constexpr qsizetype kMaxQStringLength = 64 * 1024;

struct OffsetState {
    std::once_flag once;
    bool available = false;
    intptr_t slide = 0;
    uintptr_t helper1 = 0; // absolute addresses (slide applied)
    uintptr_t helper2 = 0;
    const LineLayout *layout = nullptr;
    QString status;
};

OffsetState &offsetState()
{
    static OffsetState *s = new OffsetState;
    return *s;
}

bool hasSuffix(const char *s, const char *suffix)
{
    const size_t ls = strlen(s), lf = strlen(suffix);
    return ls >= lf && strcmp(s + ls - lf, suffix) == 0;
}

QString bundleString(NSString *key)
{
    @autoreleasepool {
        id value = [[NSBundle mainBundle] objectForInfoDictionaryKey:key];
        return [value isKindOfClass:[NSString class]] ? QString::fromNSString(value) : QString();
    }
}

bool signatureMatches(uintptr_t address, const uint32_t *expected, size_t count)
{
    uint32_t actual[8] = {};
    if (count > 8 || !safeRead(reinterpret_cast<const void *>(address), actual, count * sizeof(uint32_t)))
        return false;
    return memcmp(actual, expected, count * sizeof(uint32_t)) == 0;
}

// The executable this process runs (LINE or LineCall) and its ASLR slide; *isCall tells which.
bool findLcTextImage(intptr_t *slide, bool *isCall)
{
    const uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        const char *name = _dyld_get_image_name(i);
        if (!name)
            continue;
        for (const char *suffix : { kLineImage, kCallImage }) {
            if (hasSuffix(name, suffix)) {
                if (slide)
                    *slide = _dyld_get_image_vmaddr_slide(i);
                if (isCall)
                    *isCall = suffix == kCallImage;
                return true;
            }
        }
    }
    return false;
}

void computeOffsetState(OffsetState &s)
{
#if !defined(__arm64__)
    s.status = QStringLiteral("disabled: offsets are only valid for the arm64 slice");
    return;
#else
    bool isCall = false;
    if (!findLcTextImage(&s.slide, &isCall)) {
        s.status = QStringLiteral("disabled: neither LINE nor LineCall executable image found");
        return;
    }
    const QString shortVersion = bundleString(@"CFBundleShortVersionString");
    const QString build = bundleString(@"CFBundleVersion");
    const LineLayout *layout = nullptr;
    for (const LineLayout &candidate : kLayouts) {
        if (shortVersion == QLatin1StringView(candidate.shortVersion) && build == QLatin1StringView(candidate.build))
            layout = &candidate;
    }
    const bool forced = !layout && qEnvironmentVariableIntValue("LINE_A11Y_FORCE_OFFSETS") == 1;
    if (forced)
        layout = &kLayouts[std::size(kLayouts) - 1];
    if (!layout) {
        s.status = QStringLiteral("disabled: LINE %1 (%2) is not a verified build").arg(shortVersion, build);
        return;
    }
    const LcTextHelpers &helpers = isCall ? layout->call : layout->line;
    const uintptr_t h1 = helpers.helper1 + s.slide;
    const uintptr_t h2 = helpers.helper2 + s.slide;
    if (!signatureMatches(h1, kHelper1Signature, std::size(kHelper1Signature))
        || !signatureMatches(h2, kHelper2Signature, std::size(kHelper2Signature))) {
        s.status = QStringLiteral("disabled: instruction signature mismatch at LcTextPainter helpers");
        return;
    }
    s.available = true;
    s.layout = layout;
    s.helper1 = h1;
    s.helper2 = h2;
    s.status = QStringLiteral("enabled: LINE %1 (%2), slide 0x%3%4")
                   .arg(shortVersion, build, QString::number(qulonglong(s.slide), 16),
                        forced ? QStringLiteral(" [forced]") : QString());
#endif
}

void ensureOffsetState()
{
    OffsetState &s = offsetState();
    std::call_once(s.once, [&s] {
        computeOffsetState(s);
        a11yLog("[introspect] offsets %s", qPrintable(s.status));
    });
}

bool isPlausibleText(const QString &text)
{
    if (text.isEmpty() || text.size() > 4096)
        return false;
    int printable = 0;
    for (const QChar c : text) {
        const ushort u = c.unicode();
        if (u < 0x20 && u != '\n' && u != '\t' && u != '\r')
            return false;
        if (c.isNonCharacter() || (c.isSurrogate() && !text.isValidUtf16()))
            return false;
        if (c.isLetterOrNumber() || c.isPunct() || c.isSymbol() || c.isHighSurrogate())
            ++printable;
    }
    return printable > 0;
}

QString stringProperty(const QObject *o, const char *name)
{
    const QMetaObject *mo = o->metaObject();
    const int index = mo->indexOfProperty(name);
    if (index < 0)
        return QString();
    const QVariant v = mo->property(index).read(o);
    return v.metaType().id() == QMetaType::QString ? v.toString() : QString();
}

bool isPasswordWidget(const QWidget *w)
{
    if (inheritsClass(w, "PasswordTextField"))
        return true;
    if (auto *le = qobject_cast<const QLineEdit *>(w))
        return le->echoMode() != QLineEdit::Normal;
    return false;
}

// ---- Icon names --------------------------------------------------------------------------------

// ---- Labels ------------------------------------------------------------------------------------

// The bridge's own labels in LINE's UI languages (see label()): English, Thai, Japanese,
// Simplified Chinese, Traditional Chinese.
struct LabelTranslations {
    const char *english;
    const char *thai;
    const char *japanese;
    const char *simplifiedChinese;
    const char *traditionalChinese;
};

const LabelTranslations kLabels[] = {
    { "Show password", "แสดงรหัสผ่าน", "パスワードを表示", "显示密码", "顯示密碼" },
    { "Hide password", "ซ่อนรหัสผ่าน", "パスワードを非表示", "隐藏密码", "隱藏密碼" },
    { "Refresh QR code", "รีเฟรชคิวอาร์โค้ด", "QRコードを更新", "刷新二维码", "重新整理 QR 碼" },
    { "QR code", "คิวอาร์โค้ด", "QRコード", "二维码", "QR 碼" },
    { "Friends", "เพื่อน", "友だち", "好友", "好友" },
    { "Home", "หน้าหลัก", "ホーム", "主页", "主頁" },
    { "Chats", "แชท", "トーク", "聊天", "聊天" },
    { "Add friends", "เพิ่มเพื่อน", "友だち追加", "添加好友", "加入好友" },
    { "Timeline", "ไทม์ไลน์", "タイムライン", "动态", "貼文串" },
    { "Story", "สตอรี่", "ストーリー", "限时动态", "限時動態" },
    { "News", "ข่าว", "ニュース", "新闻", "新聞" },
    { "Settings", "การตั้งค่า", "設定", "设置", "設定" },
    { "Calls", "การโทร", "通話", "通话", "通話" },
    { "Video call", "วิดีโอคอล", "ビデオ通話", "视频通话", "視訊通話" },
    { "Voice call", "โทรด้วยเสียง", "音声通話", "语音通话", "語音通話" },
    { "Notifications", "การแจ้งเตือน", "通知", "通知", "通知" },
    { "Close", "ปิด", "閉じる", "关闭", "關閉" },
    { "Minimize", "ย่อหน้าต่าง", "最小化", "最小化", "最小化" },
    { "Maximize", "ขยายหน้าต่าง", "最大化", "最大化", "最大化" },
    { "Restore", "คืนขนาดหน้าต่าง", "元のサイズに戻す", "还原", "還原" },
    { "Search", "ค้นหา", "検索", "搜索", "搜尋" },
    { "Clear search", "ล้างการค้นหา", "検索をクリア", "清除搜索", "清除搜尋" },
    { "Clear", "ล้าง", "クリア", "清除", "清除" },
    { "More options", "ตัวเลือกเพิ่มเติม", "その他のオプション", "更多选项", "更多選項" },
    { "Call", "โทร", "通話", "通话", "通話" },
    { "End call", "วางสาย", "通話を終了", "结束通话", "結束通話" },
    { "Answer", "รับสาย", "応答", "接听", "接聽" },
    { "Decline", "ปฏิเสธสาย", "拒否", "拒绝", "拒絕" },
    { "Microphone", "ไมโครโฟน", "マイク", "麦克风", "麥克風" },
    { "Speaker", "ลำโพง", "スピーカー", "扬声器", "喇叭" },
    { "Video", "วิดีโอ", "動画", "视频", "影片" },
    { "Camera", "กล้อง", "カメラ", "摄像头", "相機" },
    { "Answer with video", "รับสายแบบวิดีโอ", "ビデオで応答", "视频接听", "以視訊接聽" },
    { "Incoming call", "สายเรียกเข้า", "着信", "来电", "來電" },
    { "Microphone off", "ปิดไมโครโฟนอยู่", "マイクオフ", "麦克风已关闭", "麥克風已關閉" },
    { "Camera off", "ปิดกล้องอยู่", "カメラオフ", "摄像头已关闭", "相機已關閉" },
    { "Background blur", "เบลอพื้นหลัง", "背景ぼかし", "背景模糊", "背景模糊" },
    { "Notes", "โน้ต", "ノート", "记事本", "記事本" },
    { "Show or hide chat list", "แสดงหรือซ่อนรายการแชท", "トークリストの表示/非表示", "显示或隐藏聊天列表", "顯示或隱藏聊天列表" },
    { "Show or hide chat room, chat room shown", "แสดงหรือซ่อนห้องแชท, ห้องแชทแสดงอยู่", "トークルームの表示/非表示、表示中", "显示或隐藏聊天室，正在显示", "顯示或隱藏聊天室，顯示中" },
    { "Show or hide chat room, chat room hidden", "แสดงหรือซ่อนห้องแชท, ห้องแชทซ่อนอยู่", "トークルームの表示/非表示、非表示中", "显示或隐藏聊天室，已隐藏", "顯示或隱藏聊天室，已隱藏" },
    { "Pause", "หยุดชั่วคราว", "一時停止", "暂停", "暫停" },
    { "Play", "เล่น", "再生", "播放", "播放" },
    { "Position", "ตำแหน่ง", "再生位置", "播放位置", "播放位置" },
    { "Playback speed", "ความเร็วในการเล่น", "再生速度", "播放速度", "播放速度" },
    { "Your video", "วิดีโอของคุณ", "自分の映像", "你的视频画面", "你的影像" },
    { "%1's camera is off", "กล้องของ %1 ปิดอยู่", "%1 のカメラはオフです", "%1 的摄像头已关闭", "%1 的鏡頭已關閉" },
    { "Your microphone is off", "ไมโครโฟนของคุณปิดอยู่", "マイクはオフです", "你的麦克风已关闭", "你的麥克風已關閉" },
    { "Your camera is off", "กล้องของคุณปิดอยู่", "カメラはオフです", "你的摄像头已关闭", "你的鏡頭已關閉" },
    { "Play sound", "เล่นเสียง", "音を再生", "播放声音", "播放聲音" },
    { "Test sound", "ทดสอบเสียง", "サウンドをテスト", "测试声音", "測試聲音" },
    { "Profile settings", "ตั้งค่าโปรไฟล์", "プロフィール設定", "个人资料设置", "個人檔案設定" },
    { "Sound", "เสียง", "サウンド", "声音", "聲音" },
    { "Mute", "ปิดเสียง", "ミュート", "静音", "靜音" },
    { "Full screen", "เต็มหน้าจอ", "全画面表示", "全屏", "全螢幕" },
    { "Menu", "เมนู", "メニュー", "菜单", "選單" },
    { "Back", "ย้อนกลับ", "戻る", "返回", "返回" },
    { "Previous", "ก่อนหน้า", "前へ", "上一个", "上一個" },
    { "Next", "ถัดไป", "次へ", "下一个", "下一個" },
    { "Zoom in", "ซูมเข้า", "拡大", "放大", "放大" },
    { "Zoom out", "ซูมออก", "縮小", "缩小", "縮小" },
    { "Rotate", "หมุน", "回転", "旋转", "旋轉" },
    { "Forward", "ส่งต่อ", "転送", "转发", "轉傳" },
    { "Expand", "ขยาย", "展開", "展开", "展開" },
    { "Collapse", "ยุบ", "折りたたむ", "收起", "收合" },
    { "Add", "เพิ่ม", "追加", "添加", "新增" },
    { "Delete", "ลบ", "削除", "删除", "刪除" },
    { "Remove", "นำออก", "取り除く", "移除", "移除" },
    { "Remove %1", "นำ %1 ออก", "%1 を取り除く", "移除 %1", "移除 %1" },
    { "Edit %1", "แก้ไข%1", "%1を編集", "编辑%1", "編輯%1" },
    { "Change profile picture", "เปลี่ยนรูปโปรไฟล์", "プロフィール画像を変更", "更换头像", "更換大頭貼" },
    { "Change background picture", "เปลี่ยนภาพพื้นหลัง", "背景画像を変更", "更换背景图片", "更換背景圖片" },
    { "Edit", "แก้ไข", "編集", "编辑", "編輯" },
    { "Copy", "คัดลอก", "コピー", "复制", "複製" },
    { "Share", "แชร์", "共有", "分享", "分享" },
    { "Download", "ดาวน์โหลด", "ダウンロード", "下载", "下載" },
    { "Upload", "อัปโหลด", "アップロード", "上传", "上傳" },
    { "Save", "บันทึก", "保存", "保存", "儲存" },
    { "Open", "เปิด", "開く", "打开", "開啟" },
    { "Copy link", "คัดลอกลิงก์", "リンクをコピー", "复制链接", "複製連結" },
    { "Copy text", "คัดลอกข้อความ", "テキストをコピー", "复制文字", "複製文字" },
    { "Save as...", "บันทึกเป็น...", "名前を付けて保存...", "另存为...", "另存新檔..." },
    { "Pin", "ปักหมุด", "ピン留め", "置顶", "釘選" },
    { "Unpin", "เลิกปักหมุด", "ピン留めを解除", "取消置顶", "取消釘選" },
    { "Mute notifications", "ปิดการแจ้งเตือน", "通知をオフ", "关闭通知", "關閉通知" },
    { "Unmute notifications", "เปิดการแจ้งเตือน", "通知をオン", "开启通知", "開啟通知" },
    { "Selected", "เลือกอยู่", "選択中", "已选择", "已選取" },
    { "Result %1 of %2", "ผลลัพธ์ %1 จาก %2", "検索結果 %1 / %2", "第 %1 个结果，共 %2 个", "第 %1 個結果，共 %2 個" },
    { "No results", "ไม่พบผลลัพธ์", "検索結果なし", "无结果", "沒有結果" },
    { "Information", "ข้อมูล", "情報", "信息", "資訊" },
    { "Help", "ความช่วยเหลือ", "ヘルプ", "帮助", "說明" },
    { "Profile", "โปรไฟล์", "プロフィール", "个人资料", "個人檔案" },
    { "Invite", "เชิญ", "招待", "邀请", "邀請" },
    { "Albums", "อัลบั้ม", "アルバム", "相册", "相簿" },
    { "Announcements", "ประกาศ", "アナウンス", "公告", "公告" },
    { "Translate", "แปล", "翻訳", "翻译", "翻譯" },
    { "Stickers and emoji", "สติกเกอร์และอีโมจิ", "スタンプと絵文字", "贴图和表情", "貼圖和表情貼" },
    { "Attach file", "แนบไฟล์", "ファイルを添付", "附加文件", "附加檔案" },
    { "Send image", "ส่งรูปภาพ", "画像を送信", "发送图片", "傳送圖片" },
    { "Take screenshot", "จับภาพหน้าจอ", "スクリーンショット", "截图", "截圖" },
    { "Voice message", "ข้อความเสียง", "ボイスメッセージ", "语音消息", "語音訊息" },
    { "Location", "ตำแหน่งที่ตั้ง", "位置情報", "位置", "位置資訊" },
    { "Send", "ส่ง", "送信", "发送", "傳送" },
    { "Keyboard", "แป้นพิมพ์", "キーボード", "键盘", "鍵盤" },
    { "Send a gift", "ส่งของขวัญ", "プレゼントを贈る", "赠送礼物", "送禮物" },
    { "Share location", "แชร์ตำแหน่ง", "位置情報を共有", "分享位置", "分享位置資訊" },
    { "Share contact", "แชร์รายชื่อติดต่อ", "連絡先を共有", "分享联系人", "分享聯絡人" },
    { "Advertisement", "โฆษณา", "広告", "广告", "廣告" },
    { "Ad options", "ตัวเลือกโฆษณา", "広告のオプション", "广告选项", "廣告選項" },
    { "Password", "รหัสผ่าน", "パスワード", "密码", "密碼" },
    { "Email address", "อีเมล", "メールアドレス", "电子邮件地址", "電子郵件地址" },
    { "Phone number", "หมายเลขโทรศัพท์", "電話番号", "电话号码", "電話號碼" },
    { "Message input", "ช่องพิมพ์ข้อความ", "メッセージ入力欄", "消息输入框", "訊息輸入框" },
    { "Message to %1", "พิมพ์ข้อความถึง %1", "%1 へのメッセージ", "发消息给 %1", "傳訊息給 %1" },
    { "Search chats", "ค้นหาแชท", "トークを検索", "搜索聊天", "搜尋聊天" },
    { "Search friends", "ค้นหาเพื่อน", "友だちを検索", "搜索好友", "搜尋好友" },
    // Colour swatches (text profile editor: CustomProfileEditorWindow)
    { "Color %1: %2", "สี %1: %2", "色 %1: %2", "颜色 %1: %2", "顏色 %1: %2" },
    { "Light %1", "%1อ่อน", "明るい%1", "浅%1", "淺%1" },
    { "Dark %1", "%1เข้ม", "暗い%1", "深%1", "深%1" },
    { "White", "ขาว", "白", "白色", "白色" },
    { "Light grey", "เทาอ่อน", "薄いグレー", "浅灰色", "淺灰色" },
    { "Grey", "เทา", "グレー", "灰色", "灰色" },
    { "Dark grey", "เทาเข้ม", "濃いグレー", "深灰色", "深灰色" },
    { "Black", "ดำ", "黒", "黑色", "黑色" },
    { "Red", "แดง", "赤", "红色", "紅色" },
    { "Orange", "ส้ม", "オレンジ", "橙色", "橘色" },
    { "Brown", "น้ำตาล", "茶色", "棕色", "棕色" },
    { "Yellow", "เหลือง", "黄色", "黄色", "黃色" },
    { "Green", "เขียว", "緑", "绿色", "綠色" },
    { "Teal", "เขียวอมฟ้า", "ターコイズ", "青绿色", "青綠色" },
    { "Blue", "ฟ้า", "青", "蓝色", "藍色" },
    { "Navy", "น้ำเงิน", "紺", "藏青色", "藏青色" },
    { "Purple", "ม่วง", "紫", "紫色", "紫色" },
    { "Pink", "ชมพู", "ピンク", "粉色", "粉紅色" },
    { "Text color", "สีตัวอักษร", "文字の色", "文字颜色", "文字顏色" },
    { "Background color", "สีพื้นหลัง", "背景色", "背景颜色", "背景顏色" },
    { "Font", "ฟอนต์", "フォント", "字体", "字型" },
    { "Pinned", "ปักหมุด", "ピン留め", "已置顶", "已置頂" },
    { "Not selected", "ไม่ได้เลือก", "未選択", "未选择", "未選取" },
    { "Loading older messages", "กำลังโหลดข้อความเก่า", "以前のメッセージを読み込み中", "正在加载更早的消息", "正在載入更早的訊息" },
    { "No older messages", "ไม่มีข้อความเก่ากว่านี้", "これより前のメッセージはありません", "没有更早的消息", "沒有更早的訊息" },
    { "Transcribe voice message", "แปลงเสียงเป็นข้อความ", "ボイスメッセージを文字に起こす", "将语音消息转为文字", "將語音訊息轉為文字" },
    { "Transcribe video", "ถอดเสียงวิดีโอเป็นข้อความ", "動画の音声を文字に起こす", "将视频语音转为文字", "將影片語音轉為文字" },
    { "Download video from YouTube", "ดาวน์โหลดวิดีโอจาก YouTube", "YouTube から動画をダウンロード", "从 YouTube 下载视频", "從 YouTube 下載影片" },
    { "LINE MR.app could not be opened for the download.", "เปิด LINE MR.app เพื่อดาวน์โหลดไม่ได้", "ダウンロードのために LINE MR.app を開けませんでした。", "无法为下载打开 LINE MR.app。", "無法為下載開啟 LINE MR.app。" },
    { "Download from YouTube is turned off in message-settings.ini.", "การดาวน์โหลดจาก YouTube ปิดอยู่ใน message-settings.ini", "YouTube からのダウンロードは message-settings.ini でオフになっています。", "从 YouTube 下载已在 message-settings.ini 中关闭。", "從 YouTube 下載已在 message-settings.ini 中關閉。" },
    { "This message has no YouTube link.", "ข้อความนี้ไม่มีลิงก์ YouTube", "このメッセージには YouTube のリンクがありません。", "此消息中没有 YouTube 链接。", "此訊息中沒有 YouTube 連結。" },
    { "LINE is busy. Press Control+Shift+Y again.", "LINE กำลังทำงานอยู่ กด Control+Shift+Y อีกครั้ง", "LINE が処理中です。もう一度 Control+Shift+Y を押してください。", "LINE 正忙。请再按一次 Control+Shift+Y。", "LINE 正忙。請再按一次 Control+Shift+Y。" },
    { "Not a voice message or video.", "ไม่ใช่ข้อความเสียงหรือวิดีโอ", "ボイスメッセージや動画ではありません。", "不是语音消息或视频。", "不是語音訊息或影片。" },
    { "LINE did not save the file. Try again.", "LINE ไม่ได้บันทึกไฟล์ กรุณาลองอีกครั้ง", "LINE はファイルを保存しませんでした。もう一度お試しください。", "LINE 未保存该文件，请重试。", "LINE 未儲存該檔案，請再試一次。" },
    { "LINE MR.app could not be opened for this.", "เปิด LINE MR.app เพื่อแปลงเสียงไม่ได้", "このために LINE MR.app を開けませんでした。", "无法为此打开 LINE MR.app。", "無法為此開啟 LINE MR.app。" },
    // Chat kinds in the chat list (ChatData.type 3 / 5; LINE's own words for them).
    { "Group", "กลุ่ม", "グループ", "群组", "群組" },
    { "OpenChat", "โอเพนแชท", "オープンチャット", "社群", "社群" },
    { "Reply to %1: %2", "ตอบกลับ %1: %2", "%1 への返信: %2", "回复 %1：%2", "回覆 %1：%2" },
    { "Original message: %1", "ข้อความเดิม: %1", "元のメッセージ: %1", "原消息：%1", "原始訊息：%1" },
    { "Go to the original message: %1", "ไปที่ข้อความต้นฉบับ: %1", "元のメッセージへ移動: %1", "转到原消息:%1", "前往原訊息:%1" },
    { "1 second", "1 วินาที", "1秒", "1秒", "1秒" },
    { "%1 seconds", "%1 วินาที", "%1秒", "%1秒", "%1秒" },
    { "1 minute", "1 นาที", "1分", "1分钟", "1分鐘" },
    { "%1 minutes", "%1 นาที", "%1分", "%1分钟", "%1分鐘" },
    { "1 hour", "1 ชั่วโมง", "1時間", "1小时", "1小時" },
    { "%1 hours", "%1 ชั่วโมง", "%1時間", "%1小时", "%1小時" },
    // Between the parts of a length ("10 minutes 54 seconds"; Japanese and Chinese write them together).
    { "{length separator}", " ", "", "", "" },
    // Message commands (Control+R ..., Command+S).
    { "This message cannot be replied to.", "ข้อความนี้ตอบกลับไม่ได้", "このメッセージには返信できません。", "无法回复此消息。", "無法回覆此訊息。" },
    { "This message takes no reactions.", "ข้อความนี้แสดงความรู้สึกไม่ได้", "このメッセージにはリアクションできません。", "此消息无法回应。", "此訊息無法回應。" },
    { "This message cannot be deleted.", "ข้อความนี้ลบไม่ได้", "このメッセージは削除できません。", "无法删除此消息。", "無法刪除此訊息。" },
    { "This message cannot be unsent.", "ข้อความนี้ยกเลิกไม่ได้", "このメッセージは送信取消できません。", "无法撤回此消息。", "無法收回此訊息。" },
    { "This message cannot be translated.", "ข้อความนี้แปลไม่ได้", "このメッセージは翻訳できません。", "无法翻译此消息。", "無法翻譯此訊息。" },
    { "Not available for this message.", "ใช้กับข้อความนี้ไม่ได้", "このメッセージでは使えません。", "不适用于此消息。", "不適用於此訊息。" },
    { "Saving this kind of message is not supported.", "บันทึกข้อความประเภทนี้ไม่ได้", "この種類のメッセージは保存できません。", "无法保存此类消息。", "無法儲存此類訊息。" },
    { "LINE offers no way to save this message (it may have expired).", "LINE ไม่มีวิธีบันทึกข้อความนี้ (อาจหมดอายุแล้ว)", "LINE にはこのメッセージを保存する方法がありません (期限切れの可能性があります)。", "LINE 无法保存此消息（可能已过期）。", "LINE 無法儲存此訊息（可能已過期）。" },
    { "LINE is busy. Press Command+S again.", "LINE กำลังทำงานอยู่ กด Command+S อีกครั้ง", "LINE が処理中です。もう一度 Command+S を押してください。", "LINE 正忙，请再按一次 Command+S。", "LINE 正忙，請再按一次 Command+S。" },
    { "Saved as %1", "บันทึกเป็น %1 แล้ว", "%1 として保存しました", "已保存为 %1", "已儲存為 %1" },
    { "The message could not be saved: %1", "บันทึกข้อความไม่ได้: %1", "メッセージを保存できませんでした: %1", "无法保存消息：%1", "無法儲存訊息：%1" },
    { "Save message as text file", "บันทึกข้อความเป็นไฟล์ข้อความ", "メッセージをテキストファイルとして保存", "将消息保存为文本文件", "將訊息儲存為文字檔" },
    { "Clear text", "ล้างข้อความ", "テキストをクリア", "清除文本", "清除文字" },
    { "Your nickname in this OpenChat", "ชื่อเล่นของคุณในโอเพนแชท", "このオープンチャットでのニックネーム", "你在此开放聊天中的昵称", "你在此社群中的暱稱" },
    { "Text field", "ช่องข้อความ", "テキスト入力欄", "文本框", "文字欄位" },
    { "Text area", "ช่องข้อความ", "テキスト入力欄", "文本框", "文字欄位" },
    { "Context menu", "เมนู", "メニュー", "菜单", "選單" },
    { "%1 options", "ตัวเลือก%1", "%1 のオプション", "%1 选项", "%1 選項" },
    { "Show %1's profile", "แสดงโปรไฟล์ %1", "%1 のプロフィールを表示", "查看 %1 的个人资料", "查看 %1 的個人資料" },
    { "React", "แสดงความรู้สึก", "リアクション", "回应", "回應" },
    { "Remove reaction", "ยกเลิกการแสดงความรู้สึก", "リアクションを取り消す", "取消回应", "取消回應" },
    { "Reaction: %1", "ความรู้สึก: %1", "リアクション: %1", "回应：%1", "回應：%1" },
    { "Reactions: %1", "ความรู้สึก: %1", "リアクション: %1", "回应：%1", "回應：%1" },
    { "%1 %2 people", "%1 %2 คน", "%1 %2人", "%1 %2 人", "%1 %2 人" },
    { "%1, %2 people", "%1, รวม %2 คน", "%1、計%2人", "%1，共 %2 人", "%1，共 %2 人" },
    { "Surprised", "ตกใจ", "びっくり", "惊讶", "驚訝" },
    { "Funny", "ตลก", "ウケる", "好笑", "好笑" },
    { "Like", "ถูกใจ", "いいね", "赞", "讚" },
    { "Jealous", "อิจฉา", "うらやましい", "羡慕", "羨慕" },
    { "Awesome", "สุดยอด", "すごい", "厉害", "厲害" },
    { "Sad", "เศร้า", "悲しい", "难过", "難過" },
    { "More reactions", "ความรู้สึกเพิ่มเติม", "その他のリアクション", "更多回应", "更多回應" },
    { "Reactions", "แสดงความรู้สึก", "リアクション", "回应", "回應" },
    { "%1, chosen", "%1, เลือกอยู่", "%1、選択中", "%1,已选", "%1,已選" },
    { "has reactions", "มีคนแสดงความรู้สึก", "リアクションあり", "有回应", "有回應" },
    { "Show the sender's profile", "แสดงโปรไฟล์ผู้ส่ง", "送信者のプロフィールを表示", "查看发送者的个人资料", "查看傳送者的個人資料" },
    { "%1 new", "ใหม่ %1", "新着 %1", "%1 条新消息", "%1 則新訊息" },
    { "Country code %1", "รหัสประเทศ %1", "国番号 %1", "国家代码 %1", "國碼 %1" },
    { "%1 members", "สมาชิก %1 คน", "メンバー %1 人", "%1 名成员", "%1 位成員" },
    { "sent by %1 on %2", "ส่งโดย %1 เมื่อ %2", "%1 が送信、%2", "由 %1 发送于 %2", "由 %1 傳送於 %2" },
    { "%1 unread messages", "ยังไม่ได้อ่าน %1 ข้อความ", "未読メッセージ %1 件", "%1 条未读消息", "%1 則未讀訊息" },
    { "Photo or sticker", "รูปภาพหรือสติกเกอร์", "写真またはスタンプ", "照片或贴图", "照片或貼圖" },
    { "Photos", "อัลบั้มรูปภาพ", "写真アルバム", "相册", "相簿" },
    { "Sticker", "สติกเกอร์", "スタンプ", "贴图", "貼圖" },
    { "Sticker %1", "สติกเกอร์ %1", "スタンプ %1", "贴图 %1", "貼圖 %1" },
    { "Emoji %1", "อิโมจิ %1", "絵文字 %1", "表情 %1", "表情貼 %1" },
    { "%1, selected, press again to send", "%1, เลือกอยู่, กดอีกครั้งเพื่อส่ง", "%1、選択中、もう一度押すと送信",
      "%1，已选择，再按一次即发送", "%1，已選取，再按一次即傳送" },
    { "Recently used", "ใช้ล่าสุด", "最近使用", "最近使用", "最近使用" },
    { "Package %1", "แพ็กเกจ %1", "パッケージ %1", "套装 %1", "套裝 %1" },
    { "LINE emoji", "อีโมจิ LINE", "LINE絵文字", "LINE 表情", "LINE 表情貼" },
    { "File", "ไฟล์", "ファイル", "文件", "檔案" },
    { "Call message", "การโทร", "通話", "通话", "通話" },
    { "Photo", "รูปภาพ", "写真", "照片", "照片" },
    { "%1 photos", "รูปภาพ %1 รูป", "写真 %1 枚", "%1 张照片", "%1 張照片" },
    { "%1 videos", "วิดีโอ %1 รายการ", "動画 %1 本", "%1 个视频", "%1 部影片" },
    { "%1 reactions", "แสดงความรู้สึก %1 คน", "リアクション %1 件", "%1 个回应", "%1 個回應" },
    { "%1 comments", "ความคิดเห็น %1 รายการ", "コメント %1 件", "%1 条评论", "%1 則留言" },
    { "Profile picture", "รูปโปรไฟล์", "プロフィール画像", "头像", "大頭貼" },
    { "You", "คุณ", "あなた", "你", "你" },
    { "Messages", "ข้อความ", "メッセージ", "消息", "訊息" },
    { "Message", "ข้อความ", "メッセージ", "消息", "訊息" },
    { "Message from %1", "ข้อความจาก %1", "%1 からのメッセージ", "来自 %1 的消息", "來自 %1 的訊息" },
    { "Services", "บริการ", "サービス", "服务", "服務" },
    { "Meeting", "ประชุม", "ミーティング", "会议", "會議" },
    { "More", "เพิ่มเติม", "その他", "更多", "更多" },
    { "Notifications off", "ปิดการแจ้งเตือนอยู่", "通知オフ", "通知已关闭", "通知已關閉" },
    { "Scroll to latest message", "เลื่อนไปข้อความล่าสุด", "最新のメッセージへ移動", "滚动到最新消息", "捲動到最新訊息" },
    { "Announcements", "ประกาศ", "アナウンス", "公告", "公告" },
    { "Show all announcements", "แสดงประกาศทั้งหมด", "アナウンスをすべて表示", "显示全部公告", "顯示全部公告" },
    { "Fold announcements", "พับประกาศ", "アナウンスを折りたたむ", "收起公告", "收合公告" },
    { "Hide thumbnails", "ซ่อนภาพย่อ", "サムネイルを隠す", "隐藏缩略图", "隱藏縮圖" },
    { "Show thumbnails", "แสดงภาพย่อ", "サムネイルを表示", "显示缩略图", "顯示縮圖" },
    { "Create chat", "สร้างแชท", "トークを作成", "创建聊天", "建立聊天" },
    { "Edit chat folders", "แก้ไขโฟลเดอร์แชท", "トークフォルダーを編集", "编辑聊天文件夹", "編輯聊天資料夾" },
    { "Accept", "ยอมรับ", "承認", "接受", "接受" },
    { "Sort", "เรียงลำดับ", "並べ替え", "排序", "排序" },
    { "Open in new window", "เปิดในหน้าต่างใหม่", "新しいウィンドウで開く", "在新窗口中打开", "在新視窗中開啟" },
    { "Close panel", "ปิดแผง", "パネルを閉じる", "关闭面板", "關閉面板" },
    { "Search results", "ผลการค้นหา", "検索結果", "搜索结果", "搜尋結果" },
    { "Show results as a list", "แสดงผลการค้นหาเป็นรายการ", "検索結果を一覧表示", "以列表显示搜索结果", "以清單顯示搜尋結果" },
    { "Previous result", "ผลการค้นหาก่อนหน้า", "前の検索結果", "上一个搜索结果", "上一個搜尋結果" },
    { "Next result", "ผลการค้นหาถัดไป", "次の検索結果", "下一个搜索结果", "下一個搜尋結果" },
    { "Go to date", "ไปยังวันที่", "日付へ移動", "转到日期", "前往日期" },
    { "Close search", "ปิดการค้นหา", "検索を閉じる", "关闭搜索", "關閉搜尋" },
    { "AI search", "ค้นหาด้วย AI", "AI検索", "AI 搜索", "AI 搜尋" },
    { "Cancel reply", "ยกเลิกการตอบกลับ", "リプライをキャンセル", "取消回复", "取消回覆" },
    { "Close ad", "ปิดโฆษณา", "広告を閉じる", "关闭广告", "關閉廣告" },
    { "Screenshot options", "ตัวเลือกการจับภาพหน้าจอ", "スクリーンショットのオプション", "截图选项", "截圖選項" },
    { "Translate text in image", "แปลข้อความในภาพ", "画像内のテキストを翻訳", "翻译图片中的文字", "翻譯圖片中的文字" },
    // Message kinds the macOS bridge reads from LINE's row delegates.
    { "Date", "วันที่", "日付", "日期", "日期" },
    { "Unread messages below", "ข้อความที่ยังไม่อ่านด้านล่าง", "ここから未読メッセージ", "以下为未读消息", "以下為未讀訊息" },
    { "Emoji", "อีโมจิ", "絵文字", "表情", "表情符號" },
    { "Contact", "รายชื่อติดต่อ", "連絡先", "联系人", "聯絡人" },
    { "Gift", "ของขวัญ", "ギフト", "礼物", "禮物" },
    { "Post", "โพสต์", "投稿", "帖子", "貼文" },
    { "Music", "เพลง", "音楽", "音乐", "音樂" },
    { "Link", "ลิงก์", "リンク", "链接", "連結" },
    { "Compressed file", "ไฟล์บีบอัด", "圧縮ファイル", "压缩文件", "壓縮檔" },
    { "1 member", "สมาชิก 1 คน", "メンバー 1 人", "1 名成员", "1 位成員" },
    // Keyboard commands (spoken feedback).
    { "No chat is open", "ยังไม่ได้เปิดแชท", "トークが開かれていません", "未打开聊天", "未開啟聊天" },
    { "No message %1", "ไม่มีข้อความที่ %1", "メッセージ %1 はありません", "没有第 %1 条消息", "沒有第 %1 則訊息" },
    { "Not available here", "ใช้ที่นี่ไม่ได้", "ここでは使用できません", "此处不可用", "此處無法使用" },
    { "No incoming call", "ไม่มีสายเรียกเข้า", "着信はありません", "没有来电", "沒有來電" },
    { "No incoming call or active call", "ไม่มีสายเรียกเข้าและไม่ได้อยู่ในการโทรสนทนา", "着信中または通話中ではありません", "没有来电，也没有正在通话", "沒有來電，也沒有正在通話" },
    { "Call in progress; caller unknown", "กำลังโทรสนทนา แต่ไม่ทราบชื่อผู้โทร", "通話中ですが、相手の名前は不明です", "正在通话，但无法确定对方姓名", "正在通話，但無法確定對方姓名" },
    { "Control+A answers, Control+D declines. From another application: Control+Shift+A or Control+Shift+D. Control+Shift+W says who is calling.",
      "Control+A รับสาย, Control+D ปฏิเสธสาย จากแอปอื่น: Control+Shift+A หรือ Control+Shift+D กด Control+Shift+W เพื่อฟังว่าใครโทรมา",
      "Control+A で応答、Control+D で拒否。他のアプリからは Control+Shift+A または Control+Shift+D。Control+Shift+W で発信者を読み上げます",
      "Control+A 接听，Control+D 拒绝。在其他应用中：Control+Shift+A 或 Control+Shift+D。Control+Shift+W 朗读来电者",
      "Control+A 接聽，Control+D 拒絕。在其他應用程式中：Control+Shift+A 或 Control+Shift+D。Control+Shift+W 朗讀來電者" },
};

QHash<QString, QString> labelsFor(UiLanguage language)
{
    QHash<QString, QString> map;
    for (const LabelTranslations &t : kLabels) {
        const char *text = t.english;
        switch (language) {
        case UiLanguage::Thai:
            text = t.thai;
            break;
        case UiLanguage::Japanese:
            text = t.japanese;
            break;
        case UiLanguage::SimplifiedChinese:
            text = t.simplifiedChinese;
            break;
        case UiLanguage::TraditionalChinese:
            text = t.traditionalChinese;
            break;
        case UiLanguage::English:
            break;
        }
        map.insert(QString::fromUtf8(t.english), QString::fromUtf8(text));
    }
    return map;
}

// LINE's UI language: the first of the app's localizations macOS picked for it (LINE follows the
// system's preferred languages; it ships en, th, ja, zh-Hans, zh-Hant, ...).
UiLanguage computeUiLanguage()
{
    QString lang;
    @autoreleasepool {
        NSString *first = [[[NSBundle mainBundle] preferredLocalizations] firstObject];
        if (first)
            lang = QString::fromNSString(first);
    }
    if (lang.isEmpty())
        lang = QLocale().name();
    lang = lang.toLower();
    if (lang.startsWith(QLatin1String("th")))
        return UiLanguage::Thai;
    if (lang.startsWith(QLatin1String("ja")))
        return UiLanguage::Japanese;
    if (lang.startsWith(QLatin1String("zh"))) {
        for (const char *traditional : { "tw", "hk", "mo", "hant" }) {
            if (lang.contains(QLatin1String(traditional)))
                return UiLanguage::TraditionalChinese;
        }
        return UiLanguage::SimplifiedChinese;
    }
    return UiLanguage::English;
}

// ---- Icon names --------------------------------------------------------------------------------

const QHash<QString, const char *> &iconLabels()
{
    static const QHash<QString, const char *> map = {
        // Exact LINE for Windows resource names (image://<category>/<name>.svg)
        { QStringLiteral("system-mini"), "Minimize" },
        { QStringLiteral("system-max"), "Maximize" },
        { QStringLiteral("system-restore"), "Restore" },
        { QStringLiteral("system-close"), "Close" },
        // Older title bars (ChatDetailTextMessageWindow): image://common/frame_*_btn.png
        { QStringLiteral("frame-max-btn"), "Maximize" },
        { QStringLiteral("frame-min-btn"), "Minimize" },
        { QStringLiteral("frame-close-btn"), "Close" },
        { QStringLiteral("login-menu"), "Menu" },
        { QStringLiteral("login-help"), "Help" },
        // Main window sidebar (image://main/gnb-*.svg) and chat window
        { QStringLiteral("gnb-friends"), "Friends" },
        { QStringLiteral("gnb-chat"), "Chats" },
        { QStringLiteral("gnb-add-friend"), "Add friends" },
        { QStringLiteral("gnb-voom"), "LINE VOOM" },
        { QStringLiteral("gnb-openchat"), "OpenChat" },
        { QStringLiteral("gnb-keep"), "Keep" },
        { QStringLiteral("gnb-hub"), "Services" },
        { QStringLiteral("gnb-service"), "Services" },
        { QStringLiteral("gnb-meeting"), "Meeting" },
        { QStringLiteral("gnb-capture"), "Take screenshot" },
        { QStringLiteral("gnb-more"), "More" },
        { QStringLiteral("gnb-os-alarm-off"), "Notifications off" },
        { QStringLiteral("gnb-os-alarm-on"), "Notifications" },
        { QStringLiteral("today-btn"), "LINE TODAY" },
        { QStringLiteral("system-full"), "Maximize" },
        { QStringLiteral("down-arrow"), "Scroll to latest message" },
        // The round down arrow over a chat scrolled up (floating_dark.png); it was read "Floating".
        { QStringLiteral("floating-dark"), "Scroll to latest message" },
        // The media viewer's arrow under the picture folds / unfolds the thumbnail strip.
        { QStringLiteral("list-down-arrow-bt"), "Hide thumbnails" },
        { QStringLiteral("list-up-arrow-bt"), "Show thumbnails" },
        { QStringLiteral("floating"), "Scroll to latest message" },
        { QStringLiteral("add-chat-floating"), "Create chat" },
        { QStringLiteral("search-cancel"), "Clear search" },
        { QStringLiteral("search-keyword-delete"), "Clear search" },
        { QStringLiteral("friend-edit-cancel"), "Clear" },
        { QStringLiteral("chatfolder-edit-icon"), "Edit chat folders" },
        { QStringLiteral("accept-bt"), "Answer" },
        { QStringLiteral("refuse-bt"), "Decline" },
        { QStringLiteral("sorting"), "Sort" },
        { QStringLiteral("new-window"), "Open in new window" },
        { QStringLiteral("panel-close"), "Close panel" },
        // In-chat search bar: the results in a window of their own, the calendar (MessageCalendarWindow).
        { QStringLiteral("chat-search-list"), "Show results as a list" },
        { QStringLiteral("chat-calendar"), "Go to date" },
        { QStringLiteral("search-close"), "Close search" },
        { QStringLiteral("ai-search"), "AI search" },
        { QStringLiteral("reply-layer-close"), "Cancel reply" },
        { QStringLiteral("banner-close"), "Close ad" },
        { QStringLiteral("chatroom-keep"), "Keep" },
        { QStringLiteral("chatroom-alarm"), "Notifications" },
        { QStringLiteral("input-sticker"), "Stickers and emoji" },
        { QStringLiteral("input-keep"), "Keep" },
        { QStringLiteral("input-file"), "Attach file" },
        { QStringLiteral("input-capture"), "Take screenshot" },
        { QStringLiteral("input-capture-option"), "Screenshot options" },
        { QStringLiteral("ocr-translate"), "Translate text in image" },
        { QStringLiteral("profile-hover-voice-call-icon"), "Voice call" },
        { QStringLiteral("profile-hover-video-call-icon"), "Video call" },
        { QStringLiteral("profile-hover-chat-icon"), "Chats" },
        // Password visibility / login
        { QStringLiteral("eye-show"), "Show password" },
        { QStringLiteral("show-eye"), "Show password" },
        { QStringLiteral("eye-open"), "Show password" },
        { QStringLiteral("eye-hide"), "Hide password" },
        { QStringLiteral("hide-eye"), "Hide password" },
        { QStringLiteral("eye-close"), "Hide password" },
        { QStringLiteral("refresh"), "Refresh QR code" },
        { QStringLiteral("qr"), "QR code" },
        { QStringLiteral("qrcode"), "QR code" },
        // Navigation sidebar
        { QStringLiteral("friend"), "Friends" },
        { QStringLiteral("friends"), "Friends" },
        { QStringLiteral("home"), "Home" },
        { QStringLiteral("chat"), "Chats" },
        { QStringLiteral("chats"), "Chats" },
        { QStringLiteral("talk"), "Chats" },
        { QStringLiteral("add-friend"), "Add friends" },
        { QStringLiteral("add-friends"), "Add friends" },
        { QStringLiteral("friend-add"), "Add friends" },
        { QStringLiteral("addfriend"), "Add friends" },
        { QStringLiteral("keep"), "Keep" },
        { QStringLiteral("timeline"), "Timeline" },
        { QStringLiteral("voom"), "LINE VOOM" },
        { QStringLiteral("story"), "Story" },
        { QStringLiteral("news"), "News" },
        { QStringLiteral("today"), "LINE TODAY" },
        { QStringLiteral("wallet"), "Wallet" },
        { QStringLiteral("openchat"), "OpenChat" },
        { QStringLiteral("open-chat"), "OpenChat" },
        { QStringLiteral("setting"), "Settings" },
        { QStringLiteral("settings"), "Settings" },
        { QStringLiteral("call"), "Calls" },
        { QStringLiteral("calls"), "Calls" },
        { QStringLiteral("voip"), "Calls" },
        { QStringLiteral("video-call"), "Video call" },
        { QStringLiteral("voice-call"), "Voice call" },
        { QStringLiteral("notification"), "Notifications" },
        { QStringLiteral("notifications"), "Notifications" },
        { QStringLiteral("noti"), "Notifications" },
        { QStringLiteral("bell"), "Notifications" },
        // Window / generic controls
        { QStringLiteral("close"), "Close" },
        { QStringLiteral("x"), "Close" },
        { QStringLiteral("minimize"), "Minimize" },
        { QStringLiteral("maximize"), "Maximize" },
        { QStringLiteral("search"), "Search" },
        { QStringLiteral("search-delete"), "Clear search" },
        { QStringLiteral("clear"), "Clear" },
        { QStringLiteral("more"), "More options" },
        { QStringLiteral("more-icon"), "More options" },
        // Chat room header
        // LINE's reaction picker (ReactionDockWidget)
        // Named as LINE's phone app names them (user report: the heart eyes are "Like", the thumbs
        // up "Awesome"); the keys follow the resource names (ic-reaction-love.png, ...).
        { QStringLiteral("reaction-love"), "Like" },
        { QStringLiteral("reaction-fun"), "Funny" },
        { QStringLiteral("reaction-like"), "Awesome" },
        { QStringLiteral("reaction-envy"), "Jealous" },
        { QStringLiteral("reaction-surprise"), "Surprised" },
        { QStringLiteral("reaction-sad"), "Sad" },
        // The same faces drawn under a message
        { QStringLiteral("badge-love"), "Like" },
        { QStringLiteral("badge-fun"), "Funny" },
        { QStringLiteral("badge-like"), "Awesome" },
        { QStringLiteral("badge-envy"), "Jealous" },
        { QStringLiteral("badge-surprise"), "Surprised" },
        { QStringLiteral("badge-sad"), "Sad" },
        { QStringLiteral("reaction-more"), "More reactions" },
        { QStringLiteral("chatroom-call"), "Call" },
        { QStringLiteral("chatroom-video-call"), "Video call" },
        { QStringLiteral("chatroom-search"), "Search" },
        { QStringLiteral("chatroom-note"), "Notes" },
        { QStringLiteral("chatroom-more"), "More options" },
        // Call window (image://voip/...)
        { QStringLiteral("call-end-bt"), "End call" },
        { QStringLiteral("call-answer"), "Answer" },
        { QStringLiteral("call-decline"), "Decline" },
        { QStringLiteral("mic-bt"), "Microphone" },
        { QStringLiteral("speaker-bt"), "Speaker" },
        { QStringLiteral("video-bt"), "Video" },
        { QStringLiteral("camera-bt"), "Camera" },
        // Incoming-call notification (image://voip/notification/...)
        { QStringLiteral("video-accept-bt"), "Answer with video" },
        { QStringLiteral("mic-mute-bt"), "Microphone off" },
        { QStringLiteral("camera-off-bt"), "Camera off" },
        { QStringLiteral("blur-bt"), "Background blur" },
        { QStringLiteral("chevron-down-bt"), "Expand" },
        { QStringLiteral("chevron-up-bt"), "Collapse" },
        { QStringLiteral("userpopup-close"), "Close" },
        // Chat list header
        { QStringLiteral("open-bt"), "Show or hide chat list" },
        // Video ads
        { QStringLiteral("banner-pause-bt"), "Pause" },
        { QStringLiteral("banner-play-bt"), "Play" },
        { QStringLiteral("setting-play-btn-dark"), "Play sound" },
        { QStringLiteral("setting-speaker-icon"), "Test sound" },
        // Settings > Profile: the only frame-drawn button without text (opens profile settings).
        { QStringLiteral("setting-border-line"), "Profile settings" },
        { QStringLiteral("play"), "Play" },
        { QStringLiteral("banner-sound-bt"), "Sound" },
        { QStringLiteral("banner-mute-bt"), "Mute" },
        { QStringLiteral("full-screen-icon"), "Full screen" },
        { QStringLiteral("menu"), "Menu" },
        { QStringLiteral("kebab"), "More options" },
        { QStringLiteral("back"), "Back" },
        { QStringLiteral("prev"), "Previous" },
        { QStringLiteral("previous"), "Previous" },
        { QStringLiteral("next"), "Next" },
        { QStringLiteral("forward"), "Forward" },
        { QStringLiteral("arrow-left"), "Back" },
        { QStringLiteral("chevron-left"), "Back" },
        { QStringLiteral("select-close-bt"), "Remove" },
        { QStringLiteral("arrow-right"), "Next" },
        // Photo / video viewer (LineMediaPlayer.exe)
        { QStringLiteral("left-bt"), "Previous" },
        { QStringLiteral("right-bt"), "Next" },
        { QStringLiteral("zoom-in"), "Zoom in" },
        { QStringLiteral("zoom-out"), "Zoom out" },
        { QStringLiteral("rotation"), "Rotate" },
        { QStringLiteral("arrow-down"), "Expand" },
        { QStringLiteral("arrow-up"), "Collapse" },
        { QStringLiteral("expand"), "Expand" },
        { QStringLiteral("collapse"), "Collapse" },
        { QStringLiteral("add"), "Add" },
        { QStringLiteral("plus"), "Add" },
        { QStringLiteral("delete"), "Delete" },
        { QStringLiteral("trash"), "Delete" },
        { QStringLiteral("remove"), "Remove" },
        { QStringLiteral("edit"), "Edit" },
        { QStringLiteral("pencil"), "Edit" },
        { QStringLiteral("copy"), "Copy" },
        { QStringLiteral("share"), "Share" },
        { QStringLiteral("download"), "Download" },
        { QStringLiteral("upload"), "Upload" },
        { QStringLiteral("save"), "Save" },
        { QStringLiteral("pin"), "Pin" },
        { QStringLiteral("unpin"), "Unpin" },
        { QStringLiteral("mute"), "Mute notifications" },
        { QStringLiteral("unmute"), "Unmute notifications" },
        { QStringLiteral("info"), "Information" },
        { QStringLiteral("help"), "Help" },
        { QStringLiteral("profile"), "Profile" },
        { QStringLiteral("invite"), "Invite" },
        { QStringLiteral("album"), "Albums" },
        { QStringLiteral("note"), "Notes" },
        { QStringLiteral("announcement"), "Announcements" },
        { QStringLiteral("translate"), "Translate" },
        // Chat input
        { QStringLiteral("emoji"), "Stickers and emoji" },
        { QStringLiteral("emoticon"), "Stickers and emoji" },
        { QStringLiteral("sticker"), "Stickers and emoji" },
        { QStringLiteral("sticon"), "Stickers and emoji" },
        { QStringLiteral("attach"), "Attach file" },
        { QStringLiteral("attachment"), "Attach file" },
        { QStringLiteral("file"), "Attach file" },
        { QStringLiteral("clip"), "Attach file" },
        { QStringLiteral("image"), "Send image" },
        { QStringLiteral("photo"), "Send image" },
        { QStringLiteral("gallery"), "Send image" },
        { QStringLiteral("screenshot"), "Take screenshot" },
        { QStringLiteral("capture"), "Take screenshot" },
        { QStringLiteral("bg-camera-bt"), "Change background picture" },
        // Create OpenChat: the camera on the profile picture, the clear button in the name fields.
        { QStringLiteral("profile-camera-bt"), "Change profile picture" },
        { QStringLiteral("text-del-bt"), "Clear text" },
        // Text profile editor: which colours the swatches set (the chosen one is "-select").
        { QStringLiteral("font-color-default"), "Text color" },
        { QStringLiteral("font-color-select"), "Text color" },
        { QStringLiteral("bgcolor-default"), "Background color" },
        { QStringLiteral("bgcolor-select"), "Background color" },
        { QStringLiteral("camera"), "Camera" },
        { QStringLiteral("video"), "Video" },
        { QStringLiteral("mic"), "Voice message" },
        { QStringLiteral("voice"), "Voice message" },
        { QStringLiteral("send"), "Send" },
        { QStringLiteral("keyboard"), "Keyboard" },
        { QStringLiteral("gift"), "Send a gift" },
        { QStringLiteral("location"), "Share location" },
        { QStringLiteral("contact"), "Share contact" },
        // Names seen on macOS builds
        { QStringLiteral("show-password"), "Show password" },
        { QStringLiteral("eye"), "Show password" },
        { QStringLiteral("eye-closed"), "Hide password" },
        { QStringLiteral("eye-slash"), "Hide password" },
        { QStringLiteral("hide-password"), "Hide password" },
        { QStringLiteral("reload"), "Refresh QR code" },
        { QStringLiteral("qr-refresh"), "Refresh QR code" },
        { QStringLiteral("refresh-qr"), "Refresh QR code" },
        { QStringLiteral("friend-list"), "Friends" },
        { QStringLiteral("chat-list"), "Chats" },
        { QStringLiteral("config"), "Settings" },
        { QStringLiteral("preference"), "Settings" },
        { QStringLiteral("preferences"), "Settings" },
        { QStringLiteral("phone"), "Calls" },
        { QStringLiteral("alarm"), "Notifications" },
        { QStringLiteral("min"), "Minimize" },
        { QStringLiteral("max"), "Maximize" },
        { QStringLiteral("check"), "Selected" },
    };
    return map;
}


// Tokens that describe state, size or decoration rather than meaning.
bool isNoiseToken(const QString &t)
{
    static const QStringList noise = {
        QStringLiteral("res"), QStringLiteral("img"), QStringLiteral("imgs"), QStringLiteral("images"),
        QStringLiteral("icon"), QStringLiteral("icons"), QStringLiteral("ico"), QStringLiteral("ic"),
        QStringLiteral("btn"), QStringLiteral("button"), QStringLiteral("normal"), QStringLiteral("nor"),
        QStringLiteral("hover"), QStringLiteral("over"), QStringLiteral("press"), QStringLiteral("pressed"),
        QStringLiteral("on"), QStringLiteral("off"), QStringLiteral("dis"), QStringLiteral("disable"),
        QStringLiteral("disabled"), QStringLiteral("dimmed"), QStringLiteral("dim"), QStringLiteral("sel"),
        QStringLiteral("select"), QStringLiteral("selected"), QStringLiteral("active"),
        QStringLiteral("inactive"), QStringLiteral("focus"), QStringLiteral("focused"),
        QStringLiteral("dark"), QStringLiteral("light"), QStringLiteral("black"), QStringLiteral("white"),
        QStringLiteral("gray"), QStringLiteral("grey"), QStringLiteral("default"), QStringLiteral("new"),
        QStringLiteral("small"), QStringLiteral("large"), QStringLiteral("big"), QStringLiteral("mini"),
        QStringLiteral("png"), QStringLiteral("svg"), QStringLiteral("gnb"), QStringLiteral("lnb"),
        QStringLiteral("nav"), QStringLiteral("navi"), QStringLiteral("sidebar"), QStringLiteral("side"),
        QStringLiteral("tab"), QStringLiteral("main"), QStringLiteral("common"), QStringLiteral("titlebar"),
        QStringLiteral("toolbar"), QStringLiteral("n"), QStringLiteral("h"), QStringLiteral("p"),
        QStringLiteral("s"), QStringLiteral("d"), QStringLiteral("2x"), QStringLiteral("3x"),
        QStringLiteral("lc"), QStringLiteral("system"),
    };
    if (noise.contains(t))
        return true;
    static const QRegularExpression numeric(QStringLiteral("^\\d+(x\\d+)?$"));
    return numeric.match(t).hasMatch();
}

QStringList splitIdentifier(const QString &s)
{
    // "accessUrlTextField" -> "access Url Text Field"; separators -> space.
    QString spaced;
    spaced.reserve(s.size() * 2);
    for (qsizetype i = 0; i < s.size(); ++i) {
        const QChar c = s.at(i);
        if (c == u'_' || c == u'-' || c == u'.' || c == u'/' || c == u':' || c == u'@' || c.isSpace()) {
            spaced += u' ';
            continue;
        }
        if (i > 0 && c.isUpper() && (s.at(i - 1).isLower() || s.at(i - 1).isDigit()))
            spaced += u' ';
        spaced += c;
    }
    return spaced.toLower().split(u' ', Qt::SkipEmptyParts);
}

QString lookupIcon(const QString &key)
{
    const auto &labels = iconLabels();
    if (auto it = labels.constFind(key); it != labels.constEnd())
        return label(*it);
    return QString();
}

} // namespace

// ---- ASLR / raw memory -------------------------------------------------------------------------

bool lineImageSlide(intptr_t *slide)
{
    return findLcTextImage(slide, nullptr);
}

bool offsetsAvailable()
{
    ensureOffsetState();
    return offsetState().available;
}

QString offsetsStatus()
{
    ensureOffsetState();
    return offsetState().status;
}

bool safeRead(const void *address, void *out, size_t size)
{
    if (!address || !out || size == 0)
        return false;
    vm_size_t copied = 0;
    const kern_return_t kr = vm_read_overwrite(mach_task_self(), reinterpret_cast<vm_address_t>(address), size,
                                               reinterpret_cast<vm_address_t>(out), &copied);
    return kr == KERN_SUCCESS && copied == size;
}

QString safeReadQString(const void *address)
{
    struct RawQString {
        const void *d;
        const char16_t *ptr;
        qsizetype size;
    } raw{};
    static_assert(sizeof(RawQString) == sizeof(QString), "Unexpected QString layout");

    if (!safeRead(address, &raw, sizeof(raw)))
        return QString();
    if (raw.size <= 0 || raw.size > kMaxQStringLength || !raw.ptr)
        return QString();
    QString result(raw.size, Qt::Uninitialized);
    if (!safeRead(raw.ptr, result.data(), size_t(raw.size) * sizeof(char16_t)))
        return QString();
    return result;
}

// ---- Class helpers -----------------------------------------------------------------------------

bool inheritsClass(const QMetaObject *mo, const char *className)
{
    for (; mo; mo = mo->superClass()) {
        if (strcmp(mo->className(), className) == 0)
            return true;
    }
    return false;
}

bool inheritsClass(const QObject *object, const char *className)
{
    return object && inheritsClass(object->metaObject(), className);
}

bool inheritsAnyClass(const QObject *object, std::initializer_list<const char *> classNames)
{
    if (!object)
        return false;
    for (const QMetaObject *mo = object->metaObject(); mo; mo = mo->superClass()) {
        for (const char *name : classNames) {
            if (strcmp(mo->className(), name) == 0)
                return true;
        }
    }
    return false;
}

QWidget *ancestorInheriting(const QWidget *w, const char *className)
{
    for (QWidget *p = w ? w->parentWidget() : nullptr; p; p = p->parentWidget()) {
        if (inheritsClass(p, className))
            return p;
    }
    return nullptr;
}

bool inMentionSuggester(const QWidget *w)
{
    return w && (inheritsClass(w, "UserMentionSuggester") || ancestorInheriting(w, "UserMentionSuggester"));
}

bool viewerVideoPanelShown(const QWidget *inVideoPanel)
{
    const QWidget *panel = ancestorInheriting(inVideoPanel, "VideoPlayerPanel");
    if (!panel || !panel->isVisible())
        return false;
    const QObjectList siblings = panel->parentWidget() ? panel->parentWidget()->children() : QObjectList();
    for (qsizetype i = siblings.indexOf(const_cast<QWidget *>(panel)) + 1; i < siblings.size(); ++i) {
        if (inheritsClass(siblings.at(i), "AbstractMediaPanel") && static_cast<QWidget *>(siblings.at(i))->isVisible())
            return false; // the picture panel lies over it
    }
    return true;
}

bool inAnnouncementPanel(const QWidget *w)
{
    return w && (inheritsClass(w, "ChatAnnouncementPanel") || ancestorInheriting(w, "ChatAnnouncementPanel"));
}

bool mentionSuggesterShown(const QWidget *input)
{
    if (!input)
        return false;
    for (QWidget *c : input->window()->findChildren<QWidget *>()) {
        if (inheritsClass(c, "UserMentionSuggester") && c->isVisible())
            return true;
    }
    return false;
}

// ---- Text extraction ---------------------------------------------------------------------------

QString cleanText(const QString &text)
{
    if (text.isEmpty())
        return text;
    // LINE also escapes plain names ("Easy Read Database Search &amp; API").
    static const QRegularExpression entity(QStringLiteral("&(amp|lt|gt|quot|apos|nbsp|#\\d+);"));
    QString plain = Qt::mightBeRichText(text) || text.contains(entity)
        ? QTextDocumentFragment::fromHtml(text).toPlainText()
        : text;
    // Leftover tags in plain text ("keep balance and move forward </img>").
    static const QRegularExpression strayTag(QStringLiteral("</?(img|a|br|span|b|i|font)\\b[^>]*>"),
                                             QRegularExpression::CaseInsensitiveOption);
    plain.replace(strayTag, QStringLiteral(" "));
    plain.replace(QChar::ObjectReplacementCharacter, u' ');
    plain.replace(QChar::LineSeparator, u' ');
    plain.replace(QChar::ParagraphSeparator, u' ');
    plain.replace(QChar(0x200b), QString()); // zero-width space
    return plain.simplified();
}

QString extractLcTextString(QWidget *w)
{
    if (!w || !inheritsClass(w, "LcText"))
        return QString();

    // Some LcText subclasses do declare a property; prefer it when present.
    const QString property = cleanText(stringProperty(w, "text"));
    if (!property.isEmpty())
        return property;

    if (!offsetsAvailable())
        return QString();

    const auto fn1 = reinterpret_cast<LcTextHelper1>(offsetState().helper1);
    const auto fn2 = reinterpret_cast<LcTextHelper2>(offsetState().helper2);

    const char *painterSlot = reinterpret_cast<const char *>(w) + offsetState().layout->lcTextPainter;
    void *slotValue = nullptr;
    if (!safeRead(painterSlot, &slotValue, sizeof(slotValue)) || !slotValue)
        return QString();

    void *p1 = fn1(painterSlot);
    void *p1Inner = nullptr;
    if (!p1 || !safeRead(p1, &p1Inner, sizeof(p1Inner)) || !p1Inner)
        return QString();

    void *p2 = fn2(p1, false);
    if (!p2)
        return QString();

    void *p3 = nullptr;
    if (!safeRead(reinterpret_cast<const char *>(p2) + kLcTextDataOffset, &p3, sizeof(p3)) || !p3)
        return QString();

    QString text = safeReadQString(reinterpret_cast<const char *>(p3) + kLcTextFullTextOffset);
    if (!isPlausibleText(text))
        text = safeReadQString(reinterpret_cast<const char *>(p3) + kLcTextDisplayTextOffset);
    return isPlausibleText(text) ? cleanText(text) : QString();
}

QStringList lcTextPainterStrings(QWidget *w)
{
    if (!w || !inheritsClass(w, "LcText") || !offsetsAvailable())
        return {};
    const auto fn1 = reinterpret_cast<LcTextHelper1>(offsetState().helper1);
    const auto fn2 = reinterpret_cast<LcTextHelper2>(offsetState().helper2);
    const char *painterSlot = reinterpret_cast<const char *>(w) + offsetState().layout->lcTextPainter;
    void *slotValue = nullptr;
    if (!safeRead(painterSlot, &slotValue, sizeof(slotValue)) || !slotValue)
        return {};
    void *p1 = fn1(painterSlot);
    void *p1Inner = nullptr;
    if (!p1 || !safeRead(p1, &p1Inner, sizeof(p1Inner)) || !p1Inner)
        return {};
    void *p2 = fn2(p1, false);
    void *p3 = nullptr;
    if (!p2 || !safeRead(reinterpret_cast<const char *>(p2) + kLcTextDataOffset, &p3, sizeof(p3)) || !p3)
        return {};
    return { safeReadQString(reinterpret_cast<const char *>(p3) + kLcTextFullTextOffset),
             safeReadQString(reinterpret_cast<const char *>(p3) + kLcTextDisplayTextOffset) };
}

ChatMessageFields readChatMessageData(const QObject *data)
{
    ChatMessageFields fields;
    if (!data || !offsetsAvailable() || !inheritsClass(data, "ChatMessageData"))
        return fields;
    const char *base = reinterpret_cast<const char *>(data);
    auto read = [base](ptrdiff_t offset) {
        const QString text = safeReadQString(base + offset);
        return isPlausibleText(text) ? text : QString();
    };
    fields.id = read(kChatMessageIdOffset);
    fields.mediaPath = read(kChatMessageMediaOffset);
    fields.senderMid = read(kChatMessageSenderOffset);
    if (fields.senderMid.size() != 33) // "u" / "c" / "r" + 32 hex digits
        fields.senderMid.clear();
    fields.senderImage = read(kChatMessageSenderImageOffset);
    fields.text = read(kChatMessageTextOffset);
    fields.fileName = read(kChatMessageFileNameOffset);
    fields.fileSize = read(kChatMessageFileSizeOffset);
    fields.fileStatus = read(kChatMessageFileStatusOffset);
    fields.timeLabel = read(kChatMessageTimeOffset);
    const LineLayout &layout = *offsetState().layout;
    fields.senderName = read(layout.chatMessageSenderName);
    fields.receipt = read(layout.chatMessageReceipt);
    fields.contactMid = read(0x268);
    if (fields.contactMid.size() != 33)
        fields.contactMid.clear();
    if (layout.chatMessageDuration) { // LINE 26.6
        fields.duration = read(layout.chatMessageDuration);
        fields.locationTitle = read(0x3d0);
    }
    return fields;
}

QString lcImageSource(const QWidget *image)
{
    if (!image || !offsetsAvailable() || !inheritsClass(image, "LcImage"))
        return QString();
    const QString source = safeReadQString(reinterpret_cast<const char *>(image) + offsetState().layout->lcImageSource);
    return isPlausibleText(source) && source.startsWith(QLatin1StringView("image://")) ? source : QString();
}

QString iconSource(const QWidget *w)
{
    for (const char *prop : { "iconSource", "source", "defaultSource" }) {
        const QVariant v = readProperty(w, prop);
        if (v.metaType().id() == QMetaType::QString && !v.toString().isEmpty())
            return v.toString();
    }
    return lcImageSource(w);
}

bool lcListDelegateDataPointerAvailable()
{
    return offsetsAvailable();
}

quintptr lcListDelegateDataPointer(const QWidget *delegate)
{
    if (!delegate || !offsetsAvailable() || !inheritsClass(delegate, "LcListDelegateWidget"))
        return 0;
    quintptr value = 0;
    if (!safeRead(reinterpret_cast<const char *>(delegate) + offsetState().layout->listDelegateData, &value, sizeof(value)))
        return 0;
    return value;
}

QString extractLcWidgetToolTip(QWidget *w)
{
    if (!w)
        return QString();
    const QString tip = cleanText(w->toolTip());
    if (!tip.isEmpty())
        return tip;
    if (!inheritsClass(w, "LcWidget") || !offsetsAvailable())
        return QString();
    const QString raw = safeReadQString(reinterpret_cast<const char *>(w) + kLcWidgetToolTipOffset);
    return isPlausibleText(raw) ? cleanText(raw) : QString();
}

int chatSearchArrow(const QWidget *w)
{
    if (!inheritsClass(w, "LcButton") || !iconSource(w).endsWith(QLatin1StringView("/down-arrow.svg")) || !w->parentWidget())
        return 0;
    // The search bar's arrows sit beside the result counter ("41/42") and the clear button; the other
    // down arrows (scroll to the newest message) do not.
    bool searchBar = false;
    for (QObject *sibling : w->parentWidget()->children()) {
        if (sibling != w && inheritsClass(sibling, "LcButton")
            && iconSource(static_cast<QWidget *>(sibling)).contains(QLatin1StringView("search-keyword-delete")))
            searchBar = true;
    }
    if (!searchBar)
        return 0;
    return qRound(readProperty(w, "rotationAngle").toDouble()) % 360 == 180 ? -1 : 1;
}

QString humanizeIconName(const QString &iconName)
{
    QString name = iconName.trimmed();
    if (name.isEmpty())
        return QString();
    // Photos, avatars and ads are file paths or URLs, not icons.
    if (name.startsWith(QLatin1String("file:")) || name.startsWith(QLatin1String("http"))
        || name.startsWith(u'/'))
        return QString();
    // Strip URL scheme / query, directories and the file extension.
    if (const qsizetype q = name.indexOf(u'?'); q >= 0)
        name.truncate(q);
    if (const qsizetype slash = name.lastIndexOf(u'/'); slash >= 0)
        name = name.mid(slash + 1);
    if (const qsizetype dot = name.lastIndexOf(u'.'); dot > 0)
        name.truncate(dot);
    static const QRegularExpression scale(QStringLiteral("@\\d+x$"));
    name.remove(scale);

    const QStringList all = splitIdentifier(name);
    if (const QString exact = lookupIcon(all.join(u'-')); !exact.isEmpty())
        return exact;
    QStringList tokens;
    for (const QString &t : all) {
        if (!isNoiseToken(t))
            tokens << t;
    }
    if (tokens.isEmpty())
        return QString();
    if (const QString dashed = lookupIcon(tokens.join(u'-')); !dashed.isEmpty())
        return dashed;
    if (const QString joined = lookupIcon(tokens.join(QString())); !joined.isEmpty())
        return joined;
    // Longest contiguous token run with a known label wins ("gnb_friend_add_count" -> "Add friends");
    // among equally long runs the last one, since names lead with their area ("setting_close").
    for (qsizetype len = tokens.size() - 1; len >= 1; --len) {
        for (qsizetype start = tokens.size() - len; start >= 0; --start) {
            if (const QString hit = lookupIcon(tokens.mid(start, len).join(u'-')); !hit.isEmpty())
                return hit;
        }
    }
    QString words = tokens.join(u' ');
    words[0] = words[0].toUpper();
    return words;
}

QString humanizeIdentifier(const QString &identifier)
{
    static const QStringList widgetSuffixes = {
        QStringLiteral("text field"), QStringLiteral("textfield"), QStringLiteral("text edit"),
        QStringLiteral("text area"), QStringLiteral("line edit"), QStringLiteral("button"),
        QStringLiteral("btn"), QStringLiteral("label"), QStringLiteral("text"), QStringLiteral("panel"),
        QStringLiteral("widget"), QStringLiteral("input"), QStringLiteral("field"), QStringLiteral("edit"),
    };
    QStringList tokens = splitIdentifier(identifier);
    QString phrase = tokens.join(u' ');
    for (const QString &suffix : widgetSuffixes) {
        if (phrase.endsWith(u' ' + suffix)) {
            phrase.chop(suffix.size() + 1);
            break;
        }
    }
    tokens = phrase.split(u' ', Qt::SkipEmptyParts);
    while (!tokens.isEmpty() && (tokens.first() == u"btn" || tokens.first() == u"lc" || tokens.first() == u"m"))
        tokens.removeFirst();
    if (tokens.isEmpty())
        return QString();
    if (const QString hit = lookupIcon(tokens.join(u'-')); !hit.isEmpty())
        return hit;
    QString words = tokens.join(u' ');
    words[0] = words[0].toUpper();
    return words;
}

QString widgetText(QWidget *w)
{
    if (!w || isPasswordWidget(w))
        return QString();

    const QString explicitName = cleanText(w->accessibleName());
    if (!explicitName.isEmpty())
        return explicitName;

    if (auto *label = qobject_cast<QLabel *>(w))
        return cleanText(label->text());
    if (auto *button = qobject_cast<QAbstractButton *>(w))
        return cleanText(button->text());
    if (auto *edit = qobject_cast<QLineEdit *>(w))
        return cleanText(edit->text());
    if (auto *edit = qobject_cast<QTextEdit *>(w))
        return cleanText(edit->toPlainText());
    if (auto *edit = qobject_cast<QPlainTextEdit *>(w))
        return cleanText(edit->toPlainText());

    if (inheritsClass(w, "LcText"))
        return extractLcTextString(w);

    if (inheritsAnyClass(w, { "HighlightableTextWidget", "LcLabel" }) || w->metaObject()->indexOfProperty("text") >= 0)
        return cleanText(stringProperty(w, "text"));
    return QString();
}

namespace {

void gatherTexts(QWidget *root, QWidget *parent, QList<PositionedText> &out, int depth)
{
    if (depth > 24 || out.size() > 256)
        return;
    for (QObject *child : parent->children()) {
        if (!child->isWidgetType())
            continue;
        auto *c = static_cast<QWidget *>(child);
        if (c->isWindow() || c->isHidden() || c->width() <= 0 || c->height() <= 0)
            continue;
        const QString text = widgetText(c);
        if (!text.isEmpty()) {
            out.append({ c->mapTo(root, QPoint(0, 0)), c->size(), text });
            continue; // the widget's text already represents its subtree
        }
        gatherTexts(root, c, out, depth + 1);
    }
}

} // namespace

QList<PositionedText> collectPositionedChildTexts(QWidget *root)
{
    QList<PositionedText> items;
    if (!root)
        return items;
    gatherTexts(root, root, items, 0);
    std::stable_sort(items.begin(), items.end(), [](const PositionedText &a, const PositionedText &b) {
        return a.pos.y() != b.pos.y() ? a.pos.y() < b.pos.y() : a.pos.x() < b.pos.x();
    });
    // A timestamp at the top right usually starts a pixel or two above the name on its left;
    // group such items into one line so the name is read first.
    QList<PositionedText> ordered;
    ordered.reserve(items.size());
    for (qsizetype start = 0; start < items.size();) {
        int lineTop = items[start].pos.y();
        int lineBottom = lineTop + items[start].size.height();
        qsizetype end = start + 1;
        while (end < items.size()) {
            const int centre = items[end].pos.y() + items[end].size.height() / 2;
            if (centre < lineTop || centre > lineBottom)
                break;
            lineBottom = qMax(lineBottom, items[end].pos.y() + items[end].size.height());
            ++end;
        }
        QList<PositionedText> line = items.mid(start, end - start);
        std::stable_sort(line.begin(), line.end(),
                         [](const PositionedText &a, const PositionedText &b) { return a.pos.x() < b.pos.x(); });
        ordered += line;
        start = end;
    }
    return ordered;
}

QString collectVisibleChildTexts(QWidget *root, const QString &separator)
{
    QStringList parts;
    for (const PositionedText &item : collectPositionedChildTexts(root)) {
        if (parts.isEmpty() || parts.constLast() != item.text)
            parts << item.text;
    }
    return parts.join(separator);
}

bool isBadgeText(const QString &text)
{
    static const QRegularExpression badge(QStringLiteral("^\\(?\\d+\\+?\\)?$"));
    return badge.match(text.trimmed()).hasMatch();
}

QString nearbyLabelText(QWidget *w)
{
    QWidget *parent = w ? w->parentWidget() : nullptr;
    if (!parent)
        return QString();

    const QRect g = w->geometry();
    QString best;
    int bestScore = INT_MAX;
    for (QObject *child : parent->children()) {
        if (child == w || !child->isWidgetType())
            continue;
        auto *c = static_cast<QWidget *>(child);
        if (c->isHidden() || c->isWindow())
            continue;
        if (qobject_cast<QLineEdit *>(c) || qobject_cast<QTextEdit *>(c) || qobject_cast<QAbstractButton *>(c)
            || inheritsAnyClass(c, { "LcButton", "LcCheckBox", "LcTextField", "LcTextArea" }))
            continue;
        const QRect cg = c->geometry();
        const int dy = qAbs(cg.center().y() - g.center().y());
        int score = INT_MAX;
        if (dy <= qMax(g.height(), cg.height()) / 2) {
            if (cg.left() >= g.right())
                score = cg.left() - g.right();               // same row, to the right
            else if (cg.right() <= g.left())
                score = 1000 + g.left() - cg.right();        // same row, to the left
        } else if (cg.bottom() <= g.top() && g.top() - cg.bottom() < 48
                   && cg.left() < g.right() && cg.right() > g.left()) {
            score = 2000 + g.top() - cg.bottom();            // directly above
        }
        if (score >= bestScore)
            continue;
        QString text = widgetText(c);
        if (text.isEmpty())
            text = collectVisibleChildTexts(c, QStringLiteral(" "));
        if (!text.isEmpty() && !isBadgeText(text)) {
            best = text;
            bestScore = score;
        }
    }
    return best;
}

QString labelAboveText(QWidget *w)
{
    QWidget *window = w ? w->window() : nullptr;
    if (!window || w == window)
        return QString();
    const QRect g(w->mapTo(window, QPoint()), w->size());
    QWidget *best = nullptr;
    // Nearest container first: hidden pages stacked at the same place have labels there too.
    for (QWidget *scope = w->parentWidget(); scope && !best && scope != window; scope = scope->parentWidget()) {
        int bestGap = 41;
        for (QWidget *c : scope->findChildren<QWidget *>()) {
            // A combo box under a checkbox sets that option ("Lock LINE when idle for" + "1 hour").
            if (!inheritsAnyClass(c, { "LcText", "LcCheckBox" }) || !c->isVisible())
                continue;
            const QRect t(c->mapTo(window, QPoint()), c->size());
            const int gap = g.top() - t.bottom();
            if (gap < 0 || gap >= bestGap || t.left() > g.left() + 8 || t.right() < g.left())
                continue;
            best = c;
            bestGap = gap;
        }
    }
    if (!best)
        return QString();
    return inheritsClass(best, "LcText") ? extractLcTextString(best) : widgetText(best);
}

// ---- Properties --------------------------------------------------------------------------------

QVariant readProperty(const QObject *o, const char *name)
{
    const QMetaObject *mo = o->metaObject();
    const int index = mo->indexOfProperty(name);
    if (index >= 0)
        return mo->property(index).read(o);
    return o->property(name); // dynamic property, invalid QVariant if absent
}

QString stringProp(const QObject *o, const char *name)
{
    const QVariant v = readProperty(o, name);
    return v.metaType().id() == QMetaType::QString ? cleanText(v.toString()) : QString();
}

int boolProp(const QObject *o, const char *name)
{
    const QVariant v = readProperty(o, name);
    if (!v.isValid() || v.metaType().id() != QMetaType::Bool)
        return -1;
    return v.toBool() ? 1 : 0;
}

// ---- Links ---------------------------------------------------------------------------------------

QString firstWebAddress(const QStringList &lines)
{
    // (Thai text may follow an address without a space.)
    static const QRegularExpression address(QStringLiteral("(?:https?://|www\\.)[^\\s<>\"\\x{0E00}-\\x{0E7F}]+"),
                                            QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression continuation(QStringLiteral("^[^\\s<>\"\\x{0E00}-\\x{0E7F}]+$"));
    static const QRegularExpression urlPart(QStringLiteral("[/?=&%#_.\\-\\d]"));
    for (qsizetype i = 0; i < lines.size(); ++i) {
        const QString line = lines[i].trimmed();
        const QRegularExpressionMatch m = address.match(line);
        if (!m.hasMatch())
            continue;
        QString url = m.captured(0);
        // LINE wraps a long address after "/" or anywhere: the rest is the next lines without spaces
        // that look like part of an address (a lone word after a short address is not).
        if (m.capturedEnd(0) == line.size()) {
            for (qsizetype j = i + 1; j < lines.size(); ++j) {
                const QString next = lines[j].trimmed();
                if (!continuation.match(next).hasMatch() || !urlPart.match(next).hasMatch())
                    break;
                url += next;
            }
        }
        // Punctuation after an address belongs to the sentence.
        while (!url.isEmpty()) {
            const QChar last = url.back();
            if (QStringLiteral(".,;:!?'”’").contains(last) || (last == u')' && url.count(u'(') < url.count(u')')))
                url.chop(1);
            else
                break;
        }
        if (url.startsWith(QLatin1StringView("www."), Qt::CaseInsensitive))
            url.prepend(QLatin1StringView("http://"));
        return url;
    }
    return QString();
}

QString firstLinkTarget(const QString &html)
{
    // LINE keeps links of a message as <a href="..."> inside its text (ChatMessageData +0x2e0).
    static const QRegularExpression href(QStringLiteral("<a\\s[^>]*href\\s*=\\s*[\"']([^\"']+)[\"']"),
                                         QRegularExpression::CaseInsensitiveOption);
    const QRegularExpressionMatch m = href.match(html);
    if (m.hasMatch()) {
        const QString target = QTextDocumentFragment::fromHtml(m.captured(1)).toPlainText().trimmed();
        if (target.startsWith(QLatin1StringView("http://"), Qt::CaseInsensitive)
            || target.startsWith(QLatin1StringView("https://"), Qt::CaseInsensitive))
            return target;
    }
    return firstWebAddress(QTextDocumentFragment::fromHtml(QString(html).replace(u'\n', QLatin1StringView("<br>")))
                               .toPlainText()
                               .split(u'\n'));
}

bool isYouTubeAddress(const QString &url)
{
    const QString host = QUrl(url).host().toLower();
    for (const char *domain : { "youtube.com", "youtu.be", "youtube-nocookie.com" }) {
        const QString d = QString::fromLatin1(domain);
        if (host == d || host.endsWith(u'.' + d))
            return true;
    }
    return false;
}

QString firstYouTubeAddress(const QStringList &lines)
{
    static const QRegularExpression start(QStringLiteral("(?:https?://|www\\.)"), QRegularExpression::CaseInsensitiveOption);
    for (qsizetype i = 0; i < lines.size(); ++i) {
        auto it = start.globalMatch(lines[i]);
        while (it.hasNext()) {
            const QRegularExpressionMatch m = it.next();
            const QString url = firstWebAddress(QStringList { lines[i].mid(m.capturedStart(0)) } + lines.mid(i + 1));
            if (isYouTubeAddress(url))
                return url;
        }
    }
    return QString();
}

bool openInBrowser(const QString &url)
{
    if (!url.startsWith(QLatin1StringView("http://"), Qt::CaseInsensitive)
        && !url.startsWith(QLatin1StringView("https://"), Qt::CaseInsensitive))
        return false;
    // Through macOS, not QDesktopServices (where LINE may have registered URL handlers of its own).
    @autoreleasepool {
        NSURL *target = [NSURL URLWithString:url.toNSString()];
        return target && [[NSWorkspace sharedWorkspace] openURL:target];
    }
}

// ---- Localisation ------------------------------------------------------------------------------

UiLanguage uiLanguage()
{
    static const UiLanguage language = [] {
        const UiLanguage l = computeUiLanguage();
        static const char *const names[] = { "English", "Thai", "Japanese", "Simplified Chinese", "Traditional Chinese" };
        a11yLog("[introspect] LINE UI language: %s", names[int(l)]);
        return l;
    }();
    return language;
}

QString spokenDuration(const QString &clock)
{
    static const QRegularExpression pattern(QStringLiteral("^(?:(\\d{1,2}):)?(\\d{1,2}):(\\d{2})$"));
    const QRegularExpressionMatch m = pattern.match(clock.trimmed());
    if (!m.hasMatch())
        return clock;
    const int total = m.captured(1).toInt() * 3600 + m.captured(2).toInt() * 60 + m.captured(3).toInt();
    const int hours = total / 3600, minutes = total / 60 % 60, seconds = total % 60;
    auto part = [](int n, const char *one, const char *many) { return n == 1 ? label(one) : label(many).arg(n); };
    QStringList parts;
    if (hours)
        parts << part(hours, "1 hour", "%1 hours");
    if (minutes)
        parts << part(minutes, "1 minute", "%1 minutes");
    if (seconds || parts.isEmpty())
        parts << part(seconds, "1 second", "%1 seconds");
    const QString separator = uiLanguage() == UiLanguage::English ? QStringLiteral(" ") : label("{length separator}");
    return parts.join(separator);
}

// Labels that name a LINE control in LINE's own words (user request on Windows): LINE's text for that
// control (line_strings.h), the bridge's translation only when LINE has none.
static const char *lineTextKey(const char *english)
{
    static const QHash<QByteArray, const char *> keys = {
        // The floating button under the chat list (LINE's tooltip).
        { "Create chat", "TalkChatlistFloatingCreateChat" },
        // The arrow beside the chat list's search field: LINE's tooltip names what a press does.
        { "Show or hide chat room, chat room shown", "ChatlistAllinoneCloseBtn" },
        { "Show or hide chat room, chat room hidden", "ChatlistAllinoneOpenBtn" },
        // The sidebar button (LINE's tooltip; zh_TW 會議室).
        { "Meeting", "GroupcallCreatechatButtonCreatemeeting" },
    };
    return keys.value(QByteArray(english), nullptr);
}

QString label(const char *english)
{
    if (const char *key = lineTextKey(english)) {
        if (QString text = lineText(key); !text.isEmpty())
            return text;
    }
    const QString en = QString::fromUtf8(english);
    if (uiLanguage() == UiLanguage::English)
        return en;
    static const QHash<QString, QString> labels = labelsFor(uiLanguage());
    return labels.value(en, en);
}

} // namespace line_a11y
