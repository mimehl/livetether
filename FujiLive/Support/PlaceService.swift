//
//  PlaceService.swift
//  FujiLive
//
//  水印上的「拍摄地点」。
//
//  两个硬约束决定了这个文件的形状：
//
//   1. 定位是异步的 —— 要等授权、等 GPS 收敛、还要联网反查地名（几百毫秒到几秒）。
//      而水印渲染是同步的，而且跑在后台线程（AutoDeveloper / MotionRenderer）。
//      → 定位结果先落到 PlaceCache，渲染时同步取一份最近的值。
//
//   2. 不能白等 —— 存图那一刻没缓存就最多等一小会儿（2.5 秒），等不到先不带地点出图，
//      定位在后台继续跑，下一张就有了。绝不能因为定位慢让用户干等。
//
//  隐私：地点只在本机解析、只写进水印像素，不上传任何地方。
//

import Foundation
import CoreLocation

// MARK: - 快照

/// 进程内的「当前地点」快照。
/// 线程安全：写方在主线程（定位回调），读方在后台渲染线程。
final class PlaceCache {
    static let shared = PlaceCache()

    private let lock = NSLock()
    private var value = ""
    private var stamp = Date.distantPast

    private init() {}

    /// 最近一次解析出来的地点名，没有就是空串。
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    /// 距上次成功定位过了多久。从没成功过就是无穷大。
    var age: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        guard !value.isEmpty else { return .greatestFiniteMagnitude }
        return -stamp.timeIntervalSinceNow
    }

    func store(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        value = trimmed
        stamp = Date()
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        value = ""
        stamp = .distantPast
    }
}

// MARK: - 定位

/// 管「什么时候问、怎么解析、结果给谁」。
/// 不碰水印绘制 —— 水印那边只认 PlaceCache 和 PhotoMeta.place。
@MainActor
final class PlaceService: NSObject, CLLocationManagerDelegate {

    enum Status: Equatable {
        case idle                    // 还没开始 / 还没授权
        case locating                // 正在定位
        case ready(String)           // 有地名了
        case denied                  // 用户拒绝了定位
        case unavailable(String)     // 超时 / 查不到地名
    }

    /// 状态变化回调（AppState 转成 @Published 给 UI）
    var onChange: ((Status) -> Void)?

    private(set) var status: Status = .idle {
        didSet { if oldValue != status { onChange?(status) } }
    }

    private let manager = CLLocationManager()
    private var locationContinuation: CheckedContinuation<CLLocation?, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var currentTask: Task<Void, Never>?

    override init() {
        super.init()
        manager.delegate = self
        // 只要城市 / 区，百米精度足够，也省电 —— 联机拍摄可能一整天都挂着
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    var authorization: CLAuthorizationStatus { manager.authorizationStatus }
    var isAuthorized: Bool {
        authorization == .authorizedWhenInUse || authorization == .authorizedAlways
    }

    // MARK: 对外

    /// 用户在水印设置里打开「地点」时调用 —— 这是**唯一**会弹系统授权的时机。
    /// 拍照时绝不再弹：拍到一半跳出授权框，比没有地点更糟糕。
    func activate() {
        switch manager.authorizationStatus {
        case .notDetermined:
            status = .locating
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            status = .denied
        default:
            refresh()
        }
    }

    /// 冷启动 / 回到前台时调用：已经授权才刷新，没授权就安静地什么都不做。
    func warmUp() {
        guard isAuthorized else {
            if authorization == .denied || authorization == .restricted { status = .denied }
            return
        }
        refresh()
    }

    /// 存图前调用：缓存够新直接返回；不够新就等一小会儿，超时不等。
    func ensureFresh(maxAge: TimeInterval, wait timeout: TimeInterval) async {
        guard isAuthorized else {
            status = (authorization == .denied || authorization == .restricted) ? .denied : .idle
            return
        }
        if PlaceCache.shared.age <= maxAge { return }

        let task = refresh()
        // 竞速：定位先完成就用它的结果，超时就让这一张先过去。
        // 注意 refresh 是独立的 unstructured task，这里的 cancel 不会杀掉它 ——
        // 它会在后台继续跑完并把结果存进缓存，下一张就有了。
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: 核心

    @discardableResult
    func refresh() -> Task<Void, Never> {
        if let currentTask { return currentTask }
        let task = Task { [weak self] in
            await self?.run()
            self?.currentTask = nil
        }
        currentTask = task
        return task
    }

    private func run() async {
        guard isAuthorized else {
            status = (authorization == .denied || authorization == .restricted) ? .denied : .idle
            return
        }

        status = .locating
        guard let location = await currentLocation() else {
            status = .unavailable("定位超时")
            return
        }
        guard let name = await reverseGeocode(location) else {
            status = .unavailable("查不到地名")
            return
        }
        PlaceCache.shared.store(name)
        status = .ready(name)
    }

    /// 两分钟内定过的位置直接用 —— 站在同一个景点连拍一百张，没必要一百次开 GPS。
    private func currentLocation(timeout: TimeInterval = 8) async -> CLLocation? {
        if let last = manager.location,
           -last.timestamp.timeIntervalSinceNow < 120,
           last.horizontalAccuracy > 0, last.horizontalAccuracy < 5000 {
            return last
        }

        return await withCheckedContinuation { (cont: CheckedContinuation<CLLocation?, Never>) in
            locationContinuation = cont
            manager.requestLocation()

            timeoutTask?.cancel()
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.finishLocation(nil)
            }
        }
    }

    /// continuation 只能 resume 一次 —— 超时和真实回调会赛跑，谁先到谁结算。
    private func finishLocation(_ location: CLLocation?) {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let cont = locationContinuation else { return }
        locationContinuation = nil
        cont.resume(returning: location)
    }

    private func reverseGeocode(_ location: CLLocation) async -> String? {
        let geocoder = CLGeocoder()
        guard let marks = try? await geocoder.reverseGeocodeLocation(location),
              let mark = marks.first
        else { return nil }
        let name = Self.shortName(mark)
        return name.isEmpty ? nil : name
    }

    /// 「杭州市 · 西湖区」→「杭州 · 西湖区」；国外就是「Tokyo · Shibuya」。
    /// 只取「市 / 区」两级：再细的地名会把水印那一行挤满，而街道门牌对照片没意义。
    nonisolated static func shortName(_ mark: CLPlacemark) -> String {
        let city = mark.locality ?? mark.administrativeArea ?? ""
        var district = mark.subLocality ?? mark.subAdministrativeArea ?? ""
        if district == city { district = "" }

        if city.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 有些地区只有 name（POI / 街道），只能拿它顶上
            return district.isEmpty
                ? (mark.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                : district.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return compose(city: city, district: district)
    }

    /// 城市 + 区拼成一行，太长就只留城市 —— 宁可少信息，也不能把水印撑出画面。
    /// 抽成纯函数是为了能脱离 CLPlacemark 单测（Placemark 没有公开初始化器）。
    nonisolated static func compose(city rawCity: String, district rawDistrict: String) -> String {
        var city = rawCity.trimmingCharacters(in: .whitespacesAndNewlines)
        if city.hasSuffix("市") && city.count > 2 { city.removeLast() }
        let district = rawDistrict.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !district.isEmpty, district != city else { return city }
        return (city.count + district.count + 3) > 16 ? city : "\(city) · \(district)"
    }

    // MARK: CLLocationManagerDelegate
    // 回调可能在任意线程，统一切回主线程结算。

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let last = locations.last
        Task { @MainActor [weak self] in self?.finishLocation(last) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in self?.finishLocation(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let auth = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch auth {
            case .notDetermined:
                self.status = .idle
            case .denied, .restricted:
                self.status = .denied
            default:
                self.refresh()
            }
        }
    }
}
