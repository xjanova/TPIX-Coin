import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  // หน้าที่แสดง/รับ 12 คำหรือกุญแจเปิดอยู่ — ตั้งจาก Dart (lib/utils/secure_screen.dart)
  // iOS กันแคปจอไม่ได้: บังภาพในตัวสลับแอป + บังตอนจอถูกอัด/มิเรอร์ + แจ้ง Dart เมื่อแคปจอ
  private var secureScreenOn = false
  private var appInactive = false
  private var secureScreenChannel: FlutterMethodChannel?
  private var privacyCover: UIView?
  // ข้อความใต้รูปกุญแจ ตามภาษาในแอป (ส่งมากับ setSecure) — โชว์เฉพาะตอนจอถูกอัด/มิเรอร์
  // ไม่มีข้อความ คนที่มิเรอร์จอขึ้นทีวีอยู่จะเห็นแค่จอดำ แล้วนึกว่าแอปค้าง
  private var captureMessage: String?
  private weak var captureLabel: UILabel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    setUpSecureScreen()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // ก่อนเข้าตัวสลับแอป / ศูนย์ควบคุม: ภาพที่ระบบเก็บไว้ต้องเป็นฉากบัง ไม่ใช่ 12 คำ
  override func applicationWillResignActive(_ application: UIApplication) {
    super.applicationWillResignActive(application)
    appInactive = true
    updatePrivacyCover()
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    super.applicationDidBecomeActive(application)
    appInactive = false
    updatePrivacyCover()
  }

  private func setUpSecureScreen() {
    guard let controller = window?.rootViewController as? FlutterViewController else { return }
    let channel = FlutterMethodChannel(
      name: "tpix_wallet/secure_screen", binaryMessenger: controller.binaryMessenger)
    channel.setMethodCallHandler {
      [weak self] (call: FlutterMethodCall, result: @escaping FlutterResult) in
      guard let self = self, call.method == "setSecure" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any]
      self.secureScreenOn = (args?["enabled"] as? Bool) ?? false
      if let message = args?["captureMessage"] as? String, !message.isEmpty {
        self.captureMessage = message
        self.captureLabel?.text = message
      }
      self.updatePrivacyCover()
      result(nil)
    }
    secureScreenChannel = channel

    NotificationCenter.default.addObserver(
      self, selector: #selector(screenCaptureChanged),
      name: UIScreen.capturedDidChangeNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(userTookScreenshot),
      name: UIApplication.userDidTakeScreenshotNotification, object: nil)
  }

  // เริ่ม/หยุดอัดจอ, AirPlay, มิเรอร์
  @objc private func screenCaptureChanged() {
    updatePrivacyCover()
  }

  // ภาพถูกเก็บไปแล้ว (iOS กันไม่ได้) → หน้าลับที่เปิดอยู่ขึ้นคำเตือน
  @objc private func userTookScreenshot() {
    guard secureScreenOn else { return }
    secureScreenChannel?.invokeMethod("screenshotTaken", arguments: nil)
  }

  private func updatePrivacyCover() {
    if secureScreenOn && (appInactive || UIScreen.main.isCaptured) {
      showPrivacyCover()
      // ภาพในตัวสลับแอปมีแค่รูปกุญแจ · ข้อความขึ้นเฉพาะตอนจอถูกอัด/มิเรอร์
      captureLabel?.isHidden = !UIScreen.main.isCaptured
    } else {
      hidePrivacyCover()
    }
  }

  private func showPrivacyCover() {
    guard let window = window else { return }
    if let cover = privacyCover {
      window.bringSubviewToFront(cover)
      return
    }
    let cover = UIView(frame: window.bounds)
    cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    cover.backgroundColor = UIColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1)
    let lock = UIImageView(image: UIImage(systemName: "lock.fill"))
    lock.tintColor = UIColor(white: 1, alpha: 0.4)
    lock.contentMode = .scaleAspectFit
    lock.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
    lock.center = CGPoint(x: cover.bounds.midX, y: cover.bounds.midY)
    lock.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
    cover.addSubview(lock)
    if let message = captureMessage {
      let label = UILabel(frame: CGRect(
        x: 32, y: lock.frame.maxY + 16, width: cover.bounds.width - 64, height: 88))
      label.text = message
      label.textColor = UIColor(white: 1, alpha: 0.7)
      label.font = UIFont.systemFont(ofSize: 15)
      label.textAlignment = .center
      label.numberOfLines = 0
      label.autoresizingMask = [.flexibleWidth, .flexibleTopMargin, .flexibleBottomMargin]
      label.isHidden = true
      cover.addSubview(label)
      captureLabel = label
    }
    window.addSubview(cover)
    privacyCover = cover
  }

  private func hidePrivacyCover() {
    privacyCover?.removeFromSuperview()
    privacyCover = nil
  }
}
