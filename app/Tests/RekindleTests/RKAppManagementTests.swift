import XCTest
@testable import Rekindle

final class RKAppManagementTests: XCTestCase {
    func testThirdPartyPackagesHandlesCRLFFiltersLauncherAndSorts() {
        let output = "package:com.zeta.app\r\npackage:cc.rekindle.launcher\r\n package:com.alpha.app \r\n"

        XCTAssertEqual(
            RKVMController.thirdPartyPackages(in: output),
            ["com.alpha.app", "com.zeta.app"]
        )
    }

    func testThirdPartyPackagesRejectsNoiseAndEmptyPackages() {
        let output = """
        * daemon started successfully *
        package:
        package:   \t
        not-a-package
        package:com.example.app
        """

        XCTAssertEqual(
            RKVMController.thirdPartyPackages(in: output),
            ["com.example.app"]
        )
    }

    func testDownloadFileNamesHandlesCRLFBlankLinesAndSpaces() {
        let output = "alpha.apk\r\nMy holiday photo 01.jpg\r\n\r\nrelease notes final.txt\r\n"

        XCTAssertEqual(
            RKVMController.downloadFileNames(in: output),
            ["alpha.apk", "My holiday photo 01.jpg", "release notes final.txt"]
        )
    }

    func testDownloadFileNamesFiltersOnlyADBNoiseAndBlankLines() {
        let output = "* daemon not running; starting now at tcp:5037\r\n* daemon started successfully *\r\n\r\n \t \r\nerror.log\r\nnot-a-package\r\n"

        XCTAssertEqual(
            RKVMController.downloadFileNames(in: output),
            ["error.log", "not-a-package"]
        )
    }
}
