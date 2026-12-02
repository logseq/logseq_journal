import LUIAppleBackend
import QuickLook
import SwiftUI

#if os(iOS)
import UIKit
#endif

/// The OCaml owner retains every URL until this presentation closes. The native
/// iOS page controller owns selection within one immutable media snapshot.
@MainActor enum JournalImagePreview {
  struct Media: Decodable {
    let path: String
    let video: Bool
    var url: URL { URL(fileURLWithPath: path) }
  }

  struct Properties: Decodable {
    let items: [Media]
    let selected_index: Int
    let document: Bool?
    let title: String?
  }

  private struct Event: Encodable { let type: String }

  struct View: SwiftUI.View {
    let context: LUIAppleExtensionViewContext
    @State private var opened = false
    @State private var presented = false
    #if os(macOS)
    @State private var selectedURL: URL?
    #endif

    private var properties: Properties? {
      JournalExtensions.decode(Properties.self, context: context)
    }

    private func dismissed() {
      if let data = try? JSONEncoder().encode(Event(type: "dismiss")) {
        JournalExtensions.emit(context: context, payload: data)
      }
    }

    var body: some SwiftUI.View {
      if let properties {
        let items = properties.items
        #if os(iOS)
        Color.clear
          .frame(width: 0, height: 0)
          .fullScreenCover(isPresented: $presented, onDismiss: dismissed) {
            if properties.document == true, let item = items.first {
              Document(url: item.url, title: properties.title ?? "Attachment") {
                presented = false
              }.ignoresSafeArea()
            } else {
              Pager(items: items, selectedIndex: properties.selected_index) {
                presented = false
              }.ignoresSafeArea()
            }
          }
          .onAppear {
            guard !opened, items.indices.contains(properties.selected_index) else { return }
            opened = true
            presented = true
          }
        #else
        Color.clear
          .frame(width: 0, height: 0)
          .quickLookPreview($selectedURL, in: items.map(\.url))
          .onAppear {
            guard !opened, items.indices.contains(properties.selected_index) else { return }
            opened = true
            selectedURL = items[properties.selected_index].url
          }
          .onChange(of: selectedURL) { previous, current in
            if opened, previous != nil, current == nil { dismissed() }
          }
          .onDisappear { selectedURL = nil }
        #endif
      }
    }
  }

  #if os(iOS)
  private static func closeButton(identifier: String, onClose: @escaping () -> Void) -> UIBarButtonItem {
    let button = UIButton(type: .system)
    button.setImage(UIImage(systemName: "xmark"), for: .normal)
    button.accessibilityLabel = Locale.current.language.languageCode?.identifier == "zh" ? "关闭" : "Close"
    button.accessibilityIdentifier = identifier
    button.widthAnchor.constraint(equalToConstant: 44).isActive = true
    button.heightAnchor.constraint(equalToConstant: 44).isActive = true
    button.addAction(UIAction { _ in onClose() }, for: .touchUpInside)
    let item = UIBarButtonItem(customView: button)
    // The shared glass capsule otherwise clips a custom button to 36pt tall.
    item.hidesSharedBackground = true
    return item
  }

  // Quick Look accepts a display title independently of the immutable cache URL.
  struct Document: UIViewControllerRepresentable {
    let url: URL
    let title: String
    let onClose: () -> Void

    final class Item: NSObject, QLPreviewItem {
      let previewItemURL: URL?
      let previewItemTitle: String?
      init(url: URL, title: String) {
        previewItemURL = url
        previewItemTitle = title
      }
    }
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
      let item: Item
      init(url: URL, title: String) { item = Item(url: url, title: title) }
      func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
      func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { item }
    }
    func makeCoordinator() -> Coordinator { Coordinator(url: url, title: title) }
    func makeUIViewController(context: Context) -> UINavigationController {
      let preview = QLPreviewController()
      preview.dataSource = context.coordinator
      preview.navigationItem.leftBarButtonItem = JournalImagePreview.closeButton(
        identifier: "journal-document-close", onClose: onClose)
      return UINavigationController(rootViewController: preview)
    }
    func updateUIViewController(_ navigation: UINavigationController, context: Context) {}
  }

  struct Pager: UIViewControllerRepresentable {
    let items: [Media]
    let selectedIndex: Int
    let onClose: () -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
      let screen = Screen(preview: Gallery(items: items, selectedIndex: selectedIndex))
      screen.onClose = { [weak screen] in
        screen?.save.close()
        onClose()
      }
      return UINavigationController(rootViewController: screen)
    }

    func updateUIViewController(_ navigation: UINavigationController, context: Context) {
      // The presentation is a snapshot. SwiftUI updates must not reset the
      // native controller's current page while the user is paging.
    }

    static func dismantleUIViewController(_ navigation: UINavigationController, coordinator: ()) {
      // A native List may discard temporary hosting instances. Teardown only
      // cancels their local work; SwiftUI owns the actual presentation dismissal.
      if let screen = navigation.viewControllers.first as? Screen {
        screen.save.close()
        screen.onClose = nil
        screen.preview.setVisible(false)
      }
    }
  }

  class Page: UIViewController {
    let index: Int
    let url: URL

    init(index: Int, url: URL) {
      self.index = index
      self.url = url
      super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
  }

  final class ImagePage: Page, UIScrollViewDelegate {
    private let scroll = UIScrollView()
    private let zoomContent = UIView()
    private let image = UIImageView()
    private var quarterTurns = 0
    private lazy var uprightSize = [
      image.widthAnchor.constraint(equalTo: zoomContent.widthAnchor),
      image.heightAnchor.constraint(equalTo: zoomContent.heightAnchor),
    ]
    private lazy var sidewaysSize = [
      image.widthAnchor.constraint(equalTo: zoomContent.heightAnchor),
      image.heightAnchor.constraint(equalTo: zoomContent.widthAnchor),
    ]
    var isZoomed: Bool { scroll.zoomScale > scroll.minimumZoomScale }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      scroll.delegate = self
      scroll.minimumZoomScale = 1
      scroll.maximumZoomScale = 8
      scroll.showsHorizontalScrollIndicator = false
      scroll.showsVerticalScrollIndicator = false
      scroll.contentInsetAdjustmentBehavior = .never
      scroll.panGestureRecognizer.isEnabled = false
      scroll.accessibilityIdentifier = "journal-image-zoom"
      image.image = UIImage(contentsOfFile: url.path)
      image.contentMode = .scaleAspectFit
      image.isAccessibilityElement = true
      image.accessibilityLabel = url.deletingPathExtension().lastPathComponent
      let chinese = Locale.current.language.languageCode?.identifier == "zh"
      image.accessibilityCustomActions = [
        UIAccessibilityCustomAction(name: chinese ? "切换缩放" : "Toggle Zoom") { [weak self] _ in
          guard let self else { return false }
          let viewport = scroll.bounds
          toggleZoom(at: scroll.convert(CGPoint(x: viewport.midX, y: viewport.midY), to: zoomContent))
          return true
        },
      ]
      scroll.translatesAutoresizingMaskIntoConstraints = false
      zoomContent.translatesAutoresizingMaskIntoConstraints = false
      image.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(scroll)
      scroll.addSubview(zoomContent)
      zoomContent.addSubview(image)
      NSLayoutConstraint.activate([
        scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        scroll.topAnchor.constraint(equalTo: view.topAnchor),
        scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        zoomContent.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
        zoomContent.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
        zoomContent.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
        zoomContent.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        zoomContent.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        zoomContent.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        image.centerXAnchor.constraint(equalTo: zoomContent.centerXAnchor),
        image.centerYAnchor.constraint(equalTo: zoomContent.centerYAnchor),
      ])
      fitRotatedImage()

      let doubleTap = UITapGestureRecognizer(target: self, action: #selector(zoomByDoubleTap(_:)))
      doubleTap.numberOfTapsRequired = 2
      scroll.addGestureRecognizer(doubleTap)
    }

    func setRotation(quarterTurns: Int) {
      guard self.quarterTurns != quarterTurns else { return }
      self.quarterTurns = quarterTurns
      if isViewLoaded { fitRotatedImage() }
    }

    private func fitRotatedImage() {
      scroll.setZoomScale(scroll.minimumZoomScale, animated: false)
      // Swap the image's fitting box for a sideways turn. The scroll view
      // always zooms an unrotated container with the viewport's dimensions.
      NSLayoutConstraint.deactivate(uprightSize + sidewaysSize)
      NSLayoutConstraint.activate(quarterTurns.isMultiple(of: 2) ? uprightSize : sidewaysSize)
      image.transform = CGAffineTransform(rotationAngle: CGFloat(quarterTurns) * .pi / 2)
    }

    @objc private func zoomByDoubleTap(_ gesture: UITapGestureRecognizer) {
      toggleZoom(at: gesture.location(in: zoomContent))
    }

    private func toggleZoom(at point: CGPoint) {
      if isZoomed {
        scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
        return
      }
      let width = scroll.bounds.width / 2
      let height = scroll.bounds.height / 2
      scroll.zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2,
                             width: width, height: height), animated: true)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { zoomContent }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
      // At fit size the outer page controller owns horizontal input. Once
      // zoomed, UIKit's image scroll view owns panning within the current page.
      scrollView.panGestureRecognizer.isEnabled = isZoomed
    }
  }

  final class Gallery: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private let items: [Media]
    private var rotations: [Int: Int] = [:]
    private weak var activeVideo: VideoPage?
    private var visible = false
    var onPageChanged: (() -> Void)?

    init(items: [Media], selectedIndex: Int) {
      self.items = items
      super.init(transitionStyle: .scroll, navigationOrientation: .horizontal)
      dataSource = items.count > 1 ? self : nil
      delegate = self
      if items.indices.contains(selectedIndex) {
        setViewControllers([page(at: selectedIndex)], direction: .forward, animated: false)
      }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    var currentPage: Page? { viewControllers?.first as? Page }
    var itemCount: Int { items.count }

    func rotateCurrentImage() {
      guard let image = currentPage as? ImagePage else { return }
      let quarterTurns = ((rotations[image.index] ?? 0) + 1) % 4
      rotations[image.index] = quarterTurns
      image.setRotation(quarterTurns: quarterTurns)
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.accessibilityIdentifier = "journal-image-gallery"
    }

    func setVisible(_ visible: Bool) {
      self.visible = visible
      updatePlayback()
    }

    private func updatePlayback() {
      // The native pager loads neighboring controllers before a swipe finishes.
      // Only a video on the settled, visible page is allowed to play.
      let video = visible ? currentPage as? VideoPage : nil
      guard activeVideo !== video else { return }
      activeVideo?.setPlaying(false)
      activeVideo = video
      video?.setPlaying(true)
    }

    private func page(at index: Int) -> Page {
      let item = items[index]
      if item.video { return VideoPage(index: index, url: item.url) }
      let image = ImagePage(index: index, url: item.url)
      image.setRotation(quarterTurns: rotations[index] ?? 0)
      return image
    }

    private func adjacent(to controller: UIViewController, offset: Int) -> UIViewController? {
      guard let page = controller as? Page else { return nil }
      let index = page.index + offset
      return items.indices.contains(index) ? self.page(at: index) : nil
    }

    func pageViewController(
      _ pageViewController: UIPageViewController,
      viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
      adjacent(to: viewController, offset: -1)
    }

    func pageViewController(
      _ pageViewController: UIPageViewController,
      viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
      adjacent(to: viewController, offset: 1)
    }

    func pageViewController(
      _ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]
    ) {
      // UIKit can reuse a previously created neighbor when paging back.
      if let image = pendingViewControllers.first as? ImagePage {
        image.setRotation(quarterTurns: rotations[image.index] ?? 0)
      }
    }

    func pageViewController(
      _ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
      previousViewControllers: [UIViewController], transitionCompleted completed: Bool
    ) {
      guard completed else { return }
      updatePlayback()
      onPageChanged?()
    }
  }

  /// Standard navigation keeps the page indicator and actions above the pager.
  final class Screen: UIViewController, UIGestureRecognizerDelegate {
    let preview: Gallery
    var onClose: (() -> Void)?
    private static var chinese: Bool { Locale.current.language.languageCode?.identifier == "zh" }
    private static func text(_ english: String, _ chinese: String) -> String {
      self.chinese ? chinese : english
    }
    lazy var save = JournalPhotoSave(
      dependencies: JournalPhotos.dependencies { [weak self] in self?.feedback($0) })
    lazy var saveButton = UIBarButtonItem(
      title: Self.text("Save to Photos", "保存到相册"), style: .plain, target: self,
      action: #selector(saveCurrent))

    private lazy var shareButton = UIBarButtonItem(
      systemItem: .action, primaryAction: UIAction { [weak self] _ in self?.shareCurrent() })
    private lazy var rotateButton = UIBarButtonItem(
      primaryAction: UIAction(title: "", image: UIImage(systemName: "rotate.right")) { [weak self] _ in
        self?.preview.rotateCurrentImage()
      })
    private let pageIndicator = UILabel()
    private lazy var dismissPan = UIPanGestureRecognizer(target: self, action: #selector(dismissBySwipe))

    init(preview: Gallery) {
      self.preview = preview
      super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    var currentURL: URL? { preview.currentPage?.url }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      navigationItem.leftBarButtonItem = JournalImagePreview.closeButton(
        identifier: "journal-image-close", onClose: { [weak self] in self?.onClose?() })
      saveButton.accessibilityIdentifier = "journal-save-current-image"
      rotateButton.accessibilityIdentifier = "journal-image-rotate"
      rotateButton.accessibilityLabel = Self.text("Rotate 90° Clockwise", "顺时针旋转 90°")
      pageIndicator.font = .preferredFont(forTextStyle: .subheadline)
      pageIndicator.adjustsFontForContentSizeCategory = true
      pageIndicator.adjustsFontSizeToFitWidth = true
      pageIndicator.minimumScaleFactor = 0.75
      pageIndicator.textAlignment = .center
      pageIndicator.isAccessibilityElement = true
      pageIndicator.accessibilityIdentifier = "journal-media-page-indicator"
      pageIndicator.isHidden = preview.itemCount <= 1
      preview.onPageChanged = { [weak self] in self?.updateNavigation() }
      updateNavigation()
      save.onBusyChanged = { [weak self] busy in
        self?.saveButton.isEnabled = !busy
        self?.shareButton.isEnabled = !busy
        self?.saveButton.title =
          busy ? Self.text("Saving…", "正在保存…") : Self.text("Save to Photos", "保存到相册")
      }
      addChild(preview)
      // The navigation bar offsets its title to fit the current page's
      // buttons. A separate row stays centered across images and videos.
      let content = UIStackView(arrangedSubviews: [pageIndicator, preview.view])
      content.axis = .vertical
      content.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(content)
      NSLayoutConstraint.activate([
        content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        content.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      ])
      preview.didMove(toParent: self)
      dismissPan.maximumNumberOfTouches = 1
      dismissPan.delegate = self
      preview.view.addGestureRecognizer(dismissPan)
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      preview.setVisible(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      preview.setVisible(false)
    }

    private func updateNavigation() {
      let page = preview.currentPage
      navigationItem.rightBarButtonItems =
        page is ImagePage ? [saveButton, shareButton, rotateButton] : [shareButton]
      guard preview.itemCount > 1, let page else { return }
      let position = (page.index + 1).formatted()
      let count = preview.itemCount.formatted()
      pageIndicator.text = "\(position) / \(count)"
      pageIndicator.accessibilityLabel = String(
        format: Self.text("Item %1$@ of %2$@", "第 %1$@ 项，共 %2$@ 项"), position, count)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      if let image = preview.currentPage as? ImagePage, image.isZoomed { return false }
      let velocity = dismissPan.velocity(in: preview.view)
      return velocity.y > abs(velocity.x)
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      otherGestureRecognizer is UIPanGestureRecognizer
    }

    @objc private func dismissBySwipe() {
      guard dismissPan.state == .ended else { return }
      let distance = dismissPan.translation(in: preview.view)
      let speed = dismissPan.velocity(in: preview.view)
      if distance.y > abs(distance.x),
         distance.y >= 80 || (distance.y >= 32 && speed.y >= 700) {
        preview.setVisible(false)
        onClose?()
      }
    }

    @objc private func saveCurrent() {
      guard let image = preview.currentPage as? ImagePage else { return }
      save.save(image.url)
    }

    private func shareCurrent() {
      guard let url = currentURL else { return }
      let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      activity.popoverPresentationController?.barButtonItem = shareButton
      present(activity, animated: true)
    }

    private func feedback(_ result: JournalPhotoSave.Feedback) {
      guard viewIfLoaded?.window != nil else { return }
      let title: String
      let message: String
      switch result {
      case .saved:
        title = Self.text("Saved to Photos", "已保存到相册")
        message = Self.text("The current image was saved.", "当前图片已保存。")
      case .denied:
        title = Self.text("Photo Access Denied", "未允许添加照片")
        message = Self.text(
          "Allow Journal to add photos in Settings, then try again.",
          "请在系统设置中允许 Journal 添加照片，然后重试。")
      case .restricted:
        title = Self.text("Photo Access Restricted", "添加照片受到限制")
        message = Self.text(
          "This device restricts adding photos to the library.", "此设备限制了向相册添加照片。")
      case .notImage:
        title = Self.text("Cannot Save Image", "无法保存图片")
        message = Self.text("This file is not a supported image.", "此文件不是支持的图片格式。")
      case .failed(let reason):
        title = Self.text("Save Failed", "保存失败")
        message = Self.text("The image could not be saved. Please try again.", "未能保存图片，请重试。") + " (\(reason.description))"
      }
      let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: Self.text("OK", "好"), style: .default))
      present(alert, animated: true)
    }
  }

  #endif
}
