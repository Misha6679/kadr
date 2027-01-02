import AVFoundation
import XCTest
@testable import Kadr

/// Где камера уже готова, куда она идёт, какие эмоции видно, и как это меняет монтаж.
@MainActor
final class MotionTests: XCTestCase {
    /// Повторяемый шум: тест не должен зависеть от случая.
    private struct Noise {
        var state: UInt64 = 7
        mutating func next(_ size: Double) -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Double(state >> 33) / Double(1 << 31) * 2 - 1) * size
        }
    }

    /// Большая картинка с пятнами: по ней «ездит» камера.
    private func picture() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1920, height: 720, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1920, height: 720))
        var noise = Noise()
        for _ in 0..<260 {
            context.setFillColor(gray: 0.5 + noise.next(0.45), alpha: 1)
            let x = 960 + noise.next(960), y = 360 + noise.next(360), size = 50 + noise.next(35)
            context.fillEllipse(in: CGRect(x: x, y: y, width: size, height: size))
        }
        return try XCTUnwrap(context.makeImage())
    }

    /// Кадр 640×360: центр камеры в точках картинки, наезд и наклон.
    private func shot(_ picture: CGImage, x: Double = 0, y: Double = 0, zoom: Double = 1, roll: Double = 0) throws -> GrayFrame {
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .high
        context.translateBy(x: 320, y: 180)
        context.scaleBy(x: zoom, y: zoom)
        context.rotate(by: roll)
        context.translateBy(x: -960 - x, y: -360 + y)
        context.draw(picture, in: CGRect(x: 0, y: 0, width: 1920, height: 720))
        return try XCTUnwrap(GrayFrame(XCTUnwrap(context.makeImage()), side: 160))
    }

    func testAlignment() throws {
        let picture = try picture(), start = Alignment.pyramid(try shot(picture))
        func move(_ x: Double = 0, _ y: Double = 0, _ zoom: Double = 1, _ roll: Double = 0) throws -> Alignment.Result {
            try XCTUnwrap(Alignment.between(start, Alignment.pyramid(shot(picture, x: x, y: y, zoom: zoom, roll: roll))))
        }
        let still = try move()
        XCTAssertEqual([still.x, still.y, still.scale, still.roll].map { abs($0) }.max() ?? 1, 0, accuracy: 0.0005)
        // Камера ушла вправо и вниз — картинка едет влево и вверх.
        let side = try move(32, 16)
        XCTAssertEqual(side.x, -0.05, accuracy: 0.003)
        XCTAssertEqual(side.y, -0.025, accuracy: 0.003)
        XCTAssertGreaterThan(side.fit, 0.9)
        let jump = try move(110)
        XCTAssertEqual(jump.x, -110.0 / 640, accuracy: 0.005, "рывок на шестую часть кадра")
        let closer = try move(0, 0, 1.04)
        XCTAssertEqual(closer.scale, 0.04, accuracy: 0.004, "наезд")
        XCTAssertEqual(abs(try move(0, 0, 1, 0.03).roll), 0.03, accuracy: 0.004, "наклон")
        // Другая картинка не совмещается.
        let other = Alignment.between(start, Alignment.pyramid(try shot(picture, x: 480, y: 120, zoom: 1.5)))
        XCTAssertLessThan(other?.fit ?? 0, 0.75)
    }

    /// Замеры 12 раз в секунду: в каждом отрезке своя скорость и своя дрожь.
    private func steps(_ parts: [(length: Double, x: Double, y: Double, zoom: Double, shake: Double)]) -> [CameraStep] {
        var noise = Noise(), result: [CameraStep] = [], time = 0.0
        for part in parts {
            for _ in 0..<Int((part.length * 12).rounded()) {
                result.append(CameraStep(time: time + 1.0 / 24, x: part.x + noise.next(part.shake), y: part.y + noise.next(part.shake),
                                         zoom: part.zoom + noise.next(part.shake / 4)))
                time += 1.0 / 12
            }
        }
        return result
    }

    func testPhases() throws {
        // Телефон подняли, навели, повели вправо, остановили и опустили.
        let pan = Phases.takes(steps([(1, 0.1, 1.2, 0, 0.3), (0.8, 0, 0, 0, 0.03), (3, 0.16, 0, 0, 0.03), (0.6, 0, 0, 0, 0.03), (0.8, 0, -1.5, 0, 0.3)]), from: 0, to: 6.2)
        XCTAssertEqual(pan.map(\.kind), [.move], "\(pan)")
        XCTAssertEqual(pan[0].from, 1.8, accuracy: 0.25)
        XCTAssertEqual(pan[0].to, 4.8, accuracy: 0.25)
        XCTAssertEqual(pan[0].title, "камера едет вправо")

        let push = Phases.takes(steps([(1, 0, 0, 0, 0.03), (4, 0, 0, 0.04, 0.03), (0.8, 0, 0, 0, 0.03)]), from: 0, to: 5.8)
        XCTAssertEqual(push.map(\.kind), [.move], "слабый, но ровный наезд: \(push)")
        XCTAssertEqual(push[0].from, 1, accuracy: 0.3)
        XCTAssertEqual(push[0].title, "камера наезжает")

        let back = Phases.takes(steps([(2.5, 0.2, 0, 0, 0.02), (0.5, 0, 0, 0, 0.02), (2.5, -0.2, 0, 0, 0.02)]), from: 0, to: 5.5)
        XCTAssertEqual(back.map(\.title), ["камера едет вправо", "камера едет влево"], "\(back)")

        // Говорящий человек: камера стоит, у краёв толчок от кнопки записи.
        let talk = Phases.takes(steps([(0.3, 0, 0.2, 0, 0.1), (6, 0, 0, 0, 0.04), (0.3, 0, 0.2, 0, 0.1)]), from: 0, to: 6.6)
        XCTAssertEqual(talk.map(\.kind), [.still], "\(talk)")
        XCTAssertLessThan(talk[0].from, 0.7)
        XCTAssertGreaterThan(talk[0].to, 5.9)

        // Быстро навели и долго держали: рабочая часть — покой.
        let aim = Phases.takes(steps([(1, 0.9, 0, 0, 0.05), (4, 0, 0, 0, 0.03)]), from: 0, to: 5)
        XCTAssertEqual(aim.map(\.kind), [.still], "\(aim)")
        XCTAssertGreaterThan(aim[0].from, 0.95)

        // Камера стоит, а человек входит в кадр на второй секунде.
        var enters = steps([(7, 0, 0, 0, 0.02)])
        for index in enters.indices { enters[index].stir = enters[index].time > 2 && enters[index].time < 5 ? 0.06 : 0.005 }
        let action = Phases.takes(enters, from: 0, to: 7)
        XCTAssertEqual(action.map(\.kind), [.action], "\(action)")
        XCTAssertEqual(action[0].from, 1.8, accuracy: 0.3)
        XCTAssertEqual(action[0].to, 5.3, accuracy: 0.3)

        let short = Phases.takes(steps([(0.4, 0, 0, 0, 0.02)]), from: 2, to: 2.4)
        XCTAssertEqual(short.map(\.kind), [.still], "короткий спокойный план остаётся почти целиком")
        XCTAssertGreaterThan(short[0].length, 0.3)
        XCTAssertEqual(Phases.takes([], from: 0, to: 3).count, 1)
        XCTAssertEqual(Phases.takes(steps([(1.1, 0, 0, 0, 0.02)]), from: 0, to: 1.1).map(\.kind), [.still], "секунда со штатива — не тряска")

        // Повели вправо и, не останавливаясь, вверх: это две проводки, а не одно ожидание перед ними.
        let turn = Phases.takes(steps([(2, 0, 0, 0, 0.02), (2, 0.15, 0, 0, 0.02), (2, 0, -0.15, 0, 0.02)]), from: 0, to: 6)
        XCTAssertEqual(turn.map(\.title), ["камера едет вправо", "камера идёт вверх"], "\(turn)")
        XCTAssertEqual(turn[0].from, 2, accuracy: 0.3)
        // Две секунды ожидания, потом ходьба с сильной качкой: ходьба не пропадает.
        let walk = Phases.takes(steps([(2, 0, 0, 0, 0.02), (6, 0.02, 0, 0.03, 0.25)]), from: 0, to: 8)
        XCTAssertGreaterThan(walk.last?.to ?? 0, 6, "\(walk)")
    }

    /// Телефон резко подняли от пола: пол не становится отдельным кадром. Настоящие короткие планы остаются.
    func testQuickRaise() {
        typealias Shot = CameraReader.Shot
        let calm = steps([(0.7, 0, 0, 0, 0.02)])
        var scene = steps([(0.2, 0, 1.5, 0, 0.05), (4, 0, 0, 0, 0.02)])
        for index in scene.indices { scene[index].time += 0.8 }
        let raised = CameraReader.takes([Shot(from: 0, to: 0.7, steps: calm), Shot(from: 0.8, to: 5, steps: scene)])
        XCTAssertEqual(raised.map(\.count), [0, 1], "\(raised)")
        XCTAssertGreaterThan(raised[1][0].from, 0.95)

        var second = calm
        for index in second.indices { second[index].time += 0.8 }
        let edited = CameraReader.takes([Shot(from: 0, to: 0.7, steps: calm), Shot(from: 0.8, to: 1.5, steps: second)])
        XCTAssertEqual(edited.map(\.count), [1, 1], "смонтированное видео из коротких планов")
        XCTAssertEqual(CameraReader.takes([Shot(from: 0, to: 0.7, steps: [])]).map(\.count), [1], "совсем без кадров не остаёмся")
    }

    func testOrientation() {
        func way(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGImagePropertyOrientation {
            CameraReader.orientation(CGAffineTransform(a: a, b: b, c: c, d: d, tx: 0, ty: 0))
        }
        XCTAssertEqual([way(1, 0, 0, 1), way(0, 1, -1, 0), way(-1, 0, 0, -1), way(0, -1, 1, 0)], [.up, .right, .down, .left])
        XCTAssertEqual([way(-1, 0, 0, 1), way(0, 1, 1, 0), way(1, 0, 0, -1), way(0, -1, -1, 0)], [.upMirrored, .leftMirrored, .downMirrored, .rightMirrored])
    }

    /// Замеры двух настоящих съёмок с рук. Строка — время в тысячных и ход камеры в десятитысячных доли кадра, последнее — движение в самом кадре.
    func testHandheld() throws {
        func takes(_ text: String, _ length: Double) -> [Take] {
            let steps = text.split(separator: " ").map { row -> CameraStep in
                let value = row.split(separator: ",").compactMap { Double($0) }
                guard value.count == 6 else { return CameraStep(time: value[0] / 1000, lost: true) }
                return CameraStep(time: value[0] / 1000, x: value[1] / 10000, y: value[2] / 10000, zoom: value[3] / 10000, roll: value[4] / 10000, stir: value[5] / 1000)
            }
            return Phases.takes(steps, from: 0, to: length)
        }
        // Водопад: четыре секунды покоя, рывок зума, потом камера ведёт вниз по струе.
        let fall = takes(Self.fall, 8.6)
        XCTAssertEqual(fall.map(\.kind), [.still, .move], "\(fall)")
        XCTAssertEqual(fall[0].to, 4.2, accuracy: 0.15)
        XCTAssertEqual(fall[1].from, 5, accuracy: 0.15, "рывок зума не попал в кадр")
        XCTAssertEqual(fall[1].title, "камера идёт вниз")
        // Ручей: две секунды телефон трясётся, затем ровно поднимается.
        let stream = takes(Self.stream, 11.148)
        XCTAssertEqual(stream.first?.from ?? 0, 2.1, accuracy: 0.15, "\(stream)")
        XCTAssertEqual(Set(stream.map(\.title)), ["камера идёт вверх"])
    }

    private static let fall = "33,-33,55,-10,2,3 100,-39,72,-14,2,3 167,-55,79,-5,5,4 233,-43,97,-11,-1,4 300,-47,90,-17,-1,3 367,-35,115,-3,4,5 433,-43,112,-13,2,5 500,-31,101,12,5,5 567,-43,122,-7,6,9 633,-38,116,-9,0,6 700,-43,123,-9,-1,7 767,-32,116,-13,7,8 833,-30,120,-4,8,7 900,-16,106,-6,9,6 967,-25,104,-3,7,4 1033,-31,116,-7,6,6 1100,-25,102,-6,-1,5 1167,-23,90,-3,9,4 1233,-6,89,-5,3,3 1300,-10,97,0,10,4 1367,-5,73,-7,0,3 1433,-20,65,1,5,3 1500,-26,56,-24,4,3 1567,-3,58,20,9,3 1633,-20,38,0,-4,2 1700,-5,52,3,-2,3 1767,-21,31,-19,1,4 1833,-10,21,2,-7,3 1900,-7,34,4,-1,4 1967,-25,40,-4,-10,4 2033,-18,30,22,-9,4 2100,-5,40,-1,-12,4 2167,-37,30,-26,-10,4 2233,-19,30,16,-10,5 2300,-20,28,-20,-13,4 2367,-16,41,-8,-11,4 2433,-25,23,0,-13,4 2500,-14,46,13,-9,3 2567,-17,30,-5,-18,4 2633,-26,39,-11,-16,4 2700,-29,39,-2,1,4 2767,-24,37,-13,-10,3 2833,-17,32,-15,-7,3 2900,-26,26,-6,-7,3 2967,-16,47,12,-6,3 3033,-21,31,-13,5,3 3100,-19,30,-5,-7,3 3167,-22,40,-6,-1,4 3233,-18,35,-2,3,4 3300,-35,49,-5,11,4 3367,-9,23,-7,3,5 3433,-19,40,-3,1,4 3500,-26,39,-3,3,4 3567,-33,46,-5,0,4 3633,-25,41,-6,2,3 3700,-21,43,9,5,3 3767,-29,27,-11,4,4 3833,-11,35,-2,-4,3 3900,-16,49,-6,1,3 3967,-27,40,-1,0,4 4033,-18,44,2,4,3 4100,-4,52,5,-2,4 4167,-32,48,-4,-6,5 4233,-7,43,0,9,5 4300,-4,52,22,-6,5 4367,-9,34,300,-1,40 4433,1,48,1323,-2,80 4500,3,73,3688,5,86 4567,12,82,6372,-4,97 4633,1,113,7497,-9,85 4700,22,162,6452,-7,92 4767,27,215,4578,4,112 4833,42,263,2947,3,114 4900,39,320,1889,8,124 4967,59,376,1135,9,129 5033,56,428,699,17,128 5100,81,502,445,6,121 5167,84,542,305,12,119 5233,99,610,208,10,118 5300,120,674,140,6,104 5367,145,718,35,17,101 5433,162,791,21,18,73 5500,160,841,23,7,56 5567,170,909,7,10,45 5633,208,947,38,8,55 5700,216,947,15,13,54 5767,227,968,12,8,63 5833,242,984,14,-9,64 5900,249,973,17,-1,60 5967,260,956,20,-7,68 6033,298,960,14,-9,79 6100,301,931,19,-3,79 6167,336,894,19,-5,86 6233,329,872,24,-11,91 6300,367,841,-19,-6,107 6367,369,800,9,-14,116 6433,386,766,3,-19,129 6500,391,738,7,-14,134 6567,428,687,16,-27,152 6633,418,652,15,-24,158 6700,434,610,11,-22,167 6767,432,604,5,-18,171 6833,443,565,0,-18,174 6900,453,534,11,-15,176 6967,458,517,-10,-15,177 7033,443,489,9,-28,180 7100,423,474,10,-13,175 7167,430,470,6,-14,179 7233,427,436,25,-22,173 7300,415,411,11,-11,177 7367,411,418,13,-14,177 7433,375,377,7,-12,165 7500,369,353,-4,-10,164 7567,332,351,6,-4,155 7633,319,310,10,-16,145 7700,291,283,3,-5,138 7767,264,278,9,-11,125 7833,250,255,14,-3,116 7900,236,229,-1,-6,102 7967,210,172,3,4,77 8033,181,171,11,-1,65 8100,153,168,12,13,61 8167,138,120,-9,0,41 8233,86,112,8,-5,28 8300,73,67,0,-1,20 8367,68,57,3,12,25 8433,75,67,2,-9,24 8500,15,23,0,23,22"
    private static let stream = "33,-664,-1771,-1446,-1126,460 100,-127,-2358,-2735,-896,508 167,7093,-5804,-17368,-3451,683 234,143,-1251,-583,-444,421 300,-964,-963,-906,-1220,411 367,-1154,-1803,-354,-1451,455 434,-1550,-3778,1430,-2219,412 501,-1026,-4182,1862,-1781,434 567,-637,-2568,-254,-1493,453 634,440,-4442,825,-1213,481 701,518,-1896,108,311,446 768,-701,-2702,559,-1289,443 834,5180,-3561,-21334,-3455,660 901,11301,-686,-19874,1567,712 968,-776,-6554,751,-2266,496 1035,-853,-1448,-609,316,497 1101,113,-3033,-181,-408,503 1168,1131,-4983,1032,-1018,473 1235,151,-3588,-227,-864,441 1302,-387,-4069,1102,-851,461 1368,-257,-4022,1324,-1876,497 1435,880,-4801,59,-593,492 1502,152,-1133,238,582,471 1569,506,-1824,-100,284,449 1635,-298,-1752,-1383,-361,443 1702,-1560,-2094,445,-1622,486 1769,-5682,-4111,1134,-5612,517 1836,-4742,-68,-73,-3437,563 1902,-3874,-500,-200,-2104,588 1969,-56,1463,-3922,30,569 2036,-15,482,-1794,257,534 2103,-15,-814,388,2023,490 2169,-996,-2795,-146,-185,438 2236,-1087,-3780,-19,-1192,427 2303,-1960,-2431,-511,-1941,462 2370,-1463,-1725,-174,-716,442 2436,-1511,-4692,2004,-647,417 2503,-600,-2849,386,-746,404 2570,-377,-1799,699,518,440 2637,29,-1453,-353,387,437 2703,576,-3303,57,135,412 2770,-683,-1680,465,-305,443 2837,-940,-2191,196,-116,406 2904,-562,-3056,910,-634,447 2970,-2406,-4302,3324,-1492,446 3037,-1887,-2351,1718,-1649,415 3104,-993,-1030,-218,-792,394 3171,735,-1904,-671,144,464 3238,462,-17,-1279,691,466 3304,887,-1918,-30,454,368 3371,284,-3126,1403,169,356 3438,40,-4351,2788,-650,404 3504,-20,-2386,793,-458,380 3571,256,-2549,710,-24,389 3638,-489,-2578,1386,-805,394 3705,-918,-2151,1175,-1254,388 3772,-70,-1646,264,-155,411 3838,-368,-1480,-96,-482,378 3905,-251,-3253,1485,-502,356 3972,-60,-3393,1405,-727,363 4038,-298,-3972,2346,-1356,385 4105,409,-3609,1432,19,371 4172,168,-2338,63,-202,375 4239,25,-1874,-115,-244,359 4306,212,-2028,-274,-92,350 4372,111,-2458,149,-159,352 4439,-94,-2180,285,-414,349 4506,501,-1845,40,168,367 4572,636,-1705,-277,237,375 4639,438,-1636,-321,-142,343 4706,672,-1873,67,17,335 4773,474,-2169,477,-156,334 4840,840,-1720,145,-34,345 4906,489,-1637,189,-460,359 4973,525,-1523,308,-413,361 5040,1393,-2042,593,304,388 5106,776,-878,-285,-219,385 5173,1624,-1406,175,425,373 5240,1165,-1931,680,108,375 5307,1287,-1345,283,151,370 5374,1039,-1042,170,-108,393 5440,1048,-1101,285,-64,392 5507,1066,-1306,483,68,389 5574,770,-1045,244,-57,408 5640,1081,-1803,890,225,418 5707,730,-1904,1064,-74,410 5774,822,-1321,494,-33,397 5841,928,-1027,141,33,420 5908,1012,-1321,362,81,413 5974,991,-1342,427,55,435 6041,633,-1735,686,-236,448 6108,986,-1665,401,72,436 6174,567,-1339,104,-246,476 6241,966,-2115,767,157,534 6308,557,-1727,279,-95,566 6375,653,-2081,179,46,543 6442,228,-1930,319,-350,587 6508,725,-1992,66,-18,512 6575,767,-2082,10,99,548 6642,491,-2279,72,-13,566 6709,498,-2960,432,106,559 6775,558,-2684,98,131,543 6842,404,-2249,44,-65,557 6909,636,-1884,-69,148,525 6976,589,-1881,117,18,500 7042,729,-1658,26,46,501 7109,689,-1430,154,4,506 7176,739,-1452,113,166,504 7243,825,-1608,166,282,532 7309,709,-1399,79,136,511 7376,632,-1303,99,68,505 7443,713,-1221,-13,245,501 7510,433,-1076,95,30,467 7576,699,-1170,113,263,479 7643,550,-1352,58,124,498 7710,652,-1356,133,259,490 7777,408,-1298,99,89,479 7843,271,-1283,110,-45,469 7910,481,-1091,52,133,441 7977,338,-959,117,105,435 8044,371,-895,154,172,447 8110,339,-923,174,135,433 8177,357,-1071,130,162,427 8244,338,-885,141,109,461 8311,265,-886,216,-8,471 8377,154,-792,161,-18,463 8444,220,-936,226,77,437 8511,193,-663,150,131,427 8578,-1,-601,200,141,437 8644,-25,-585,225,148,436 8711,11,-474,149,314,433 8778,-24,-623,205,309,463 8845,-93,-552,116,233,453 8911,-84,-772,272,201,460 8978,-170,-659,185,41,433 9045,-146,-471,189,-135,414 9112,-29,-400,209,27,385 9178,-189,-499,187,38,430 9245,-100,-302,165,72,377 9312,-163,-496,194,258,444 9379,-26,-341,156,217,399 9445,-12,-468,195,229,413 9512,-7,-563,212,201,418 9579,12,-451,99,167,402 9646,98,-580,148,135,413 9712,519,-548,70,223,432 9779,784,-803,11,270,400 9846,1400,-521,-11,15,437 9913,1271,-585,29,-16,428 9979,949,-243,-58,-12,382 10046,804,-9,-37,119,356 10113,440,-123,24,22,399 10180,407,-24,51,141,373 10246,140,1,32,183,309 10313,-302,40,39,133,386 10380,-1071,-70,53,216,366 10447,-1321,-198,12,215,380 10513,-1439,-291,132,274,349 10580,-1283,-444,99,161,418 10647,-1000,-570,136,209,412 10714,-1124,-786,132,87,420 10780,-1005,-1441,89,140,405 10847,-659,-1549,-21,8,412 10914,-563,-1814,74,-15,399 10981,-400,-1765,55,89,403 11047,-360,-1725,-24,65,392"

    /// Настоящий файл, снятый «вертикально»: секунда покоя, проводка, остановка, рывок. Потом другой план.
    func testWatch() async throws {
        _ = ProjectStore()
        let url = ProjectStore.mediaDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let picture = try picture()
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<210 {
            let time = Double(index) / 30
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var created: CVPixelBuffer?
            CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &created)
            let buffer = try XCTUnwrap(created)
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = try XCTUnwrap(CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 640, height: 360, bitsPerComponent: 8,
                                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            // Второй план начинается на пятой секунде: та же картинка крупнее и темнее.
            let second = time >= 5
            let x = second ? -300 : -400 + clamp(time - 1, 0, 3) * 100 + max(0, time - 4.4) * 900
            context.interpolationQuality = .high
            context.translateBy(x: 320, y: 180)
            if second { context.scaleBy(x: 1.9, y: 1.9) }
            context.translateBy(x: -960 - x, y: -360)
            context.draw(picture, in: CGRect(x: 0, y: 0, width: 1920, height: 720))
            if second {
                context.setFillColor(gray: 0, alpha: 0.6)
                context.fill(CGRect(x: 0, y: 0, width: 1920, height: 720))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        var told: [Double] = []
        let footage = try await FootageReader.watch(url, Span(from: 0, to: 7), every: 1.0 / 3, target: 3) { told.append($0) }
        XCTAssertEqual([footage.width, footage.height], [360, 640], "как на экране")
        let takes = try XCTUnwrap(footage.takes)
        let first = try XCTUnwrap(takes.first)
        XCTAssertEqual(first.kind, .move, "\(takes)")
        XCTAssertEqual(first.from, 1, accuracy: 0.25, "\(takes)")
        XCTAssertEqual(first.to, 4, accuracy: 0.3, "\(takes)")
        // Датчик повёрнут: его «вправо» на экране — «вниз».
        XCTAssertEqual(first.y, 100.0 / 640, accuracy: 0.02, "\(first)")
        XCTAssertEqual(first.x, 0, accuracy: 0.02)
        XCTAssertEqual(Set(footage.pieces.map(\.shot)), [0, 1], "смена плана: \(footage.pieces)")
        XCTAssertFalse(footage.pieces.contains { $0.from < 4.9 && $0.to > 5.05 }, "\(footage.pieces)")
        XCTAssertTrue(footage.startsLate)
        XCTAssertEqual(told, told.sorted())
        XCTAssertEqual(told.last ?? 0, 1, accuracy: 0.01)

        // Часть файла из середины: время остаётся временем файла.
        let part = try await FootageReader.watch(url, Span(from: 2, to: 4), every: 0.5, target: 3) { _ in }
        XCTAssertEqual(part.takes?.first?.from ?? 0, 2, accuracy: 0.3)
        XCTAssertEqual(part.covered, Span(from: 2, to: 4))
    }

    // MARK: - Монтаж

    private func sample() -> (Project, Library) {
        func clip(_ file: String, _ length: Int64) -> Clip { Clip(fileName: file, sourceDuration: length * 600, inPoint: 0, outPoint: length * 600) }
        var project = Project()
        project.clips = [clip("walk", 10), clip("talk", 12)]
        var library = Library()
        var walk = Footage(covered: Span(from: 0, to: 10), first: 0, width: 1080, height: 1920)
        walk.listened = true
        walk.takes = [Take(from: 2, to: 6, kind: .move, x: 0.1), Take(from: 7, to: 9.5, kind: .still)]
        walk.pieces = [Piece(from: 2, to: 6, shot: 0, blurred: false, light: 0.5, pan: 0.1, shake: 0, camera: "камера едет вправо"),
                       Piece(from: 7, to: 9.5, shot: 0, blurred: false, light: 0.5, pan: 0, shake: 0, camera: "камера стоит")]
        walk.moods = [Feeling(from: 4.5, to: 5.5, peak: 5, name: "радость", strength: 0.9)]
        var talk = Footage(covered: Span(from: 0, to: 12), first: 0, width: 1080, height: 1920)
        talk.listened = true
        talk.hasSound = true
        talk.takes = [Take(from: 3, to: 11.7, kind: .still)]
        talk.pieces = [Piece(from: 3, to: 11.7, shot: 0, blurred: false, light: 0.5, pan: 0, shake: 0, camera: "камера стоит")]
        talk.speech["ru-RU"] = Footage.Heard(words: [.init("Привет", 1, 0.5), .init("всем", 1.5, 0.5), .init("Смотрите", 6, 0.5), .init("сюда", 6.5, 0.5),
                                                     .init("Пока", 9, 0.5)], until: 12, done: true)
        talk.sounds = [Feeling(from: 6.5, to: 8, peak: 7.2, name: "смех", strength: 0.8)]
        library.footage = ["walk": walk, "talk": talk]
        return (project, library)
    }

    func testPiecesMoveToWorkingPart() throws {
        let (project, library) = sample()
        func cut(_ segments: [Montage.Segment], _ project: Project? = nil) throws -> [[Double]] {
            try Montage.build(segments, in: project ?? sample().0, library).project.clips.map { [seconds($0.inPoint), seconds($0.outPoint)] }
        }
        // Claude взял начало файла, где телефон ещё поднимают.
        XCTAssertEqual(try cut([.init(file: "walk", from: 0, to: 2)]), [[2, 4]], "та же длина, но в рабочей части")
        XCTAssertEqual(try cut([.init(file: "walk", from: 2.5, to: 4)]), [[2.5, 4]], "верный кусок не трогаем")
        XCTAssertEqual(try cut([.init(file: "walk", from: 8.5, to: 10)]), [[8, 9.5]])
        XCTAssertEqual(try cut([.init(file: "walk", from: 0, to: 9)]), [[2, 6]], "длиннее рабочей части кусок не бывает")
        // Два куска из одного места не показывают одно и то же.
        XCTAssertEqual(try cut([.init(file: "walk", from: 2, to: 3.5), .init(file: "walk", from: 0.2, to: 1.7)]), [[2, 3.5], [3.5, 5.4]], "и не режет улыбку на пике")
        // Улыбка на пятой секунде: конец сдвигается за неё.
        XCTAssertEqual(try cut([.init(file: "walk", from: 3, to: 5.1)]), [[3, 5.4]])
        // Слова важнее камеры.
        let words = try cut([.init(file: "talk", from: 0.9, to: 2.2)])
        XCTAssertEqual(words.count, 1)
        XCTAssertLessThanOrEqual(words[0][0], 1)
        XCTAssertGreaterThanOrEqual(words[0][1], 2)

        // Место, которое отметил автор, остаётся.
        var marked = project
        marked.clips[0].markers = [Marker(time: 600, text: "Вот это")]
        XCTAssertEqual(try cut([.init(file: "walk", from: 0.5, to: 1.5)], marked), [[0.5, 1.5]])
        // Вырезанное пользователем не возвращается, даже если камера там готова.
        var trimmed = project
        trimmed.clips[0].inPoint = 2400
        XCTAssertEqual(try cut([.init(file: "walk", from: 1, to: 2)], trimmed), [[4, 5.4]])

        let note = try Montage.build([.init(file: "walk", from: 0, to: 2)], in: project, library).note
        XCTAssertTrue(note.contains("начало и конец кадра уточнены: 1"), note)

        // Перебивка тоже начинается с рабочей части.
        let covered = try Montage.build([.init(file: "talk", from: 5.9, to: 7.1, cover: ("walk", 0))], in: project, library).project
        XCTAssertEqual(seconds(try XCTUnwrap(covered.overlays.first).clip.inPoint), 2, accuracy: 0.01)
        XCTAssertEqual(covered.overlays.first?.end, covered.duration)
    }

    /// Перенос куска не показывает одно место дважды и не заходит на речь.
    func testNoRepeats() throws {
        var (project, library) = sample()
        func cut(_ file: String, _ spans: [(Double, Double)]) throws -> [[Double]] {
            try Montage.build(spans.map { .init(file: file, from: $0.0, to: $0.1) }, in: project, library).project.clips
                .map { [seconds($0.inPoint), seconds($0.outPoint)] }
        }
        // Улыбка на пятой секунде показана один раз, хотя соседние куски начинаются рядом с ней.
        XCTAssertEqual(try cut("walk", [(4.6, 5.2), (3, 4.6), (5.2, 6)]), [[4.6, 5.2], [3, 4.6], [5.2, 6]])
        // Место, куда просится первый кусок, дальше нужно второму.
        XCTAssertEqual(try cut("walk", [(0.5, 2), (2, 3.4)]), [[3.4, 4.9], [2, 3.4]])
        // Свободного места нет: остаётся часть куска, где камера готова.
        XCTAssertEqual(try cut("walk", [(2, 5), (5, 7)]), [[2, 5], [5, 6]])
        // При переносе кусок зашёл бы на слово «Пока»: остаётся своя готовая часть.
        let tail = try cut("talk", [(9.5, 12)])[0]
        XCTAssertGreaterThanOrEqual(tail[0], 9.5)
        XCTAssertEqual(tail[1], 11.7)
        // Обрезанный автором клип не превращается во вспышку.
        project.clips[0].inPoint = 900
        project.clips[0].outPoint = 1500
        XCTAssertEqual(try cut("walk", [(1.5, 2.5)]), [[1.5, 2.5]])
        library.footage["walk"]?.takes = []
        XCTAssertEqual(try cut("walk", [(1.5, 2.5)]), [[1.5, 2.5]])
    }

    /// Подгонка под удары не должна вернуть в ролик опускание камеры.
    func testBeatsStayInside() throws {
        var (project, library) = sample()
        project.music = [MusicItem(fileName: "song", title: "Песня", sourceDuration: 36000, start: 0, outPoint: 36000)]
        library.tunes["song"] = Tune(length: 60, rhythm: Rhythm(bpm: 120, beats: (0..<120).map { Double($0) / 2 + 0.2 }, confidence: 1))
        let built = try Montage.build([.init(file: "walk", from: 4, to: 6), .init(file: "walk", from: 7, to: 8)], in: project, library).project
        XCTAssertLessThanOrEqual(built.clips[0].outPoint, 3600, "дальше шестой секунды камеру опускают")
    }

    /// Под музыкой шум глушится, а смех остаётся слышен.
    func testLaughterStaysAudible() throws {
        var (project, library) = sample()
        project.music = [MusicItem(fileName: "song", title: "Песня", sourceDuration: 36000, start: 0, outPoint: 36000)]
        let segments = [Montage.Segment(file: "walk", from: 2, to: 4), Montage.Segment(file: "talk", from: 7.1, to: 8)]
        XCTAssertEqual(try Montage.build(segments, in: project, library).project.clips.map(\.volume), [0, 1])
        library.footage["talk"]?.sounds = []
        XCTAssertEqual(try Montage.build(segments, in: project, library).project.clips.map(\.volume), [0, 0])
    }

    func testDescription() throws {
        var (project, library) = sample()
        library.footage["talk"]?.voice = Voice((0..<16000 * 12).map { index -> Float in
            let time = Double(index) / 16000
            return (time > 6 && time < 7 ? 0.5 : 0.05) * sinf(Float(index) * 0.1)
        }, rate: 16000, start: 0)
        project.clips[0].inPoint = 600
        let text = try XCTUnwrap(library.describe(project))
        for part in ["камера готова 2.00-6.00 и 7.00-9.50", "№1 2.00-6.00: место 2, камера едет вправо", "радость, пик 5.00", "смех, пик 7.20", "громче обычного] Смотрите сюда"] {
            XCTAssertTrue(text.contains(part), "\(part)\n\(text)")
        }
        XCTAssertFalse(text.contains("0.00-2.00"), "нерабочее место не предлагаем")
        XCTAssertTrue(text.contains("эмоции: смех 6.50-8.00, пик 7.20"), text)

        // Смех на дрожащем кадре не теряется среди картинок ровнее.
        library.footage["talk"]?.pieces = (0..<10).map { Piece(from: Double($0), to: Double($0) + 1, shot: 0, blurred: $0 == 7, light: 0.5, pan: 0, shake: 0, camera: "камера стоит") }
        XCTAssertTrue(try XCTUnwrap(library.describe(project)).contains("7.00-8.00: место 1, камера стоит, смех"))
        // Оставленный автором кусок вне рабочей части всё равно виден.
        project.clips[0].inPoint = 600
        project.clips[0].outPoint = 1080
        XCTAssertTrue(try XCTUnwrap(library.describe(project)).contains("№1 1.00-1.80: камера не успокоилась"))
        for word in ["Камера готова", "Пик не режь"] { XCTAssertTrue(ChatTools.montage.contains(word), word) }
    }

    /// Разбор версии 0.5 читается: речь из него берётся, а картинка смотрится заново.
    func testOldAnalysis() throws {
        let old = """
        {"version":1,"covered":{"from":0,"to":5},"first":0,"width":1920,"height":1080,"step":0.5,"gaze":[],"listened":true,"hasSound":true,
         "pieces":[{"from":0,"to":5,"shot":0,"blurred":false,"light":0.5,"pan":0,"faces":0,"faceHeight":0,"labels":[]}],
         "speech":{"ru-RU":{"words":[{"text":"да","start":1,"duration":0.5}],"until":5,"missed":[],"done":true}}}
        """
        let footage = try JSONDecoder().decode(Footage.self, from: Data(old.utf8))
        XCTAssertEqual(footage.words("ru-RU")?.map(\.text), ["да"])
        XCTAssertNil(footage.takes)
        XCTAssertEqual(footage.shotEnd(at: 2), 5)
        defer { try? FileManager.default.removeItem(at: Library.url("old")) }
        try Data(old.utf8).write(to: Library.url("old"))
        XCTAssertNil(Library.ready(Clip(fileName: "old", sourceDuration: 3000, inPoint: 0, outPoint: 3000)))
    }

    // MARK: - Эмоции

    func testFeelings() {
        func look(_ time: Double, _ joy: Double) -> Feeling.Look { .init(time: time, scores: [1 - joy, joy, 0, 0, 0, 0, 0, 0]) }
        let joy = [0.1, 0.6, 0.9, 0.95, 0.4, 0.7, 0.1, 0.1, 0.99, 0.1, 0.55, 0.6, 0.1]
        let found = Feeling.join(joy.enumerated().map { look(Double($0) / 2, $1) }, step: 0.5)
        XCTAssertEqual(found.map(\.name), ["радость"], "одиночный всплеск и неуверенное не считаются: \(found)")
        XCTAssertEqual(found[0].from, 0.25, accuracy: 0.01)
        XCTAssertEqual(found[0].to, 2.75, accuracy: 0.01)
        XCTAssertEqual(found[0].peak, 1.5)
        XCTAssertTrue(Feeling.join([], step: 0.5).isEmpty)

        let sounds = Reactions.join([(1, 2.5, "смех", 0.7), (1.75, 3.25, "смех", 0.9), (6, 7.5, "смех", 0.8), (1.5, 3, "крик", 0.7)])
        XCTAssertEqual(sounds.map(\.name), ["смех", "крик", "смех"])
        XCTAssertEqual([sounds[0].from, sounds[0].to, sounds[0].peak], [1, 3.25, 2.5])
    }

    /// Модель лежит в приложении и отвечает так же, как исходная FER+: числа сняты с неё на тех же картинках.
    func testFaceModel() throws {
        XCTAssertTrue(Face.isReady, "Emotions.mlmodelc нет в приложении")
        func image(_ value: (Int, Int) -> Double) throws -> CGImage {
            let bytes = (0..<64 * 64).map { UInt8(clamping: Int(value($0 % 64, $0 / 64).rounded())) }
            let data = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
            return try XCTUnwrap(CGImage(width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: data, decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent))
        }
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        let waves = try image { x, y in 128 + 100 * sin(Double(x) / 9) * cos(Double(y) / 7) }
        let scores = try XCTUnwrap(Face.answer(waves, whole))
        for (value, right) in zip(scores, [0.7214, 0.1322, 0.0618, 0.0750, 0.0055, 0.0004, 0.0025, 0.0012]) { XCTAssertEqual(value, right, accuracy: 0.06, "\(scores)") }
        XCTAssertEqual(scores.reduce(0, +), 1, accuracy: 0.001)

        // Верх лица остаётся верхом: светлая половина сверху.
        let split = try image { _, y in y < 32 ? 220 : 30 }
        let pixels = try XCTUnwrap(Face.crop(split, whole))
        XCTAssertGreaterThan(pixels[10 * 64 + 30], 200)
        XCTAssertLessThan(pixels[50 * 64 + 30], 50)
        XCTAssertNil(Face.crop(split, CGRect(x: 0, y: 0, width: 0.2, height: 0.2)), "слишком мелкое лицо")
    }
}
