import ArgumentParser
import DirectaKit
import Foundation
import Testing

@testable import directa

/** Parsing and validation for `directa register` and `directa config init`:
    trailing `-- <command...>` (`.postTerminator`) keeps nested `--` and dash
    flags intact, `--cmd` stays accepted for backwards compatibility, and
    `register --healthcheck-url` builds an HTTP healthcheck. */
@Suite struct RegisterAndConfigInitTests {
    @Test func registerAcceptsPostTerminatorCommandWithNestedDashes() throws {
        let parsed = try Register.parse(["--name", "x", "--", "tool", "--", "sh", "-c", "echo hi"])
        #expect(parsed.name == "x")
        #expect(parsed.cmd.isEmpty)
        #expect(parsed.command == ["tool", "--", "sh", "-c", "echo hi"])

        let spec = try Register.buildSpec(
            cmd: parsed.cmd, command: parsed.command, cwd: parsed.cwd,
            healthcheckUrl: parsed.healthcheckUrl, name: parsed.name, port: parsed.port
        ).get()
        #expect(spec == ServerSpec(command: ["tool", "--", "sh", "-c", "echo hi"], name: "x"))
    }

    @Test func registerKeepsCmdFlagBackwardsCompatible() throws {
        let parsed = try Register.parse(["--name", "api", "--port", "3000", "--cmd", "bun", "--cmd", "--watch"])
        let spec = try Register.buildSpec(
            cmd: parsed.cmd, command: parsed.command, cwd: parsed.cwd,
            healthcheckUrl: parsed.healthcheckUrl, name: parsed.name, port: parsed.port
        ).get()
        #expect(spec == ServerSpec(command: ["bun", "--watch"], name: "api", port: 3000))
    }

    @Test func registerRejectsMissingOrBothCommandForms() throws {
        let missing = try Register.parse(["--name", "web"])
        guard
            case .failure(let missingError) = Register.buildSpec(
                cmd: missing.cmd, command: missing.command, cwd: nil, healthcheckUrl: nil,
                name: missing.name, port: nil)
        else {
            Issue.record("expected failure when neither --cmd nor -- <command> is passed")
            return
        }
        #expect(missingError.code == .usage)
        #expect(missingError.hint == "run: directa register --name web -- <command>")

        let both = try Register.parse(["--name", "web", "--cmd", "bun", "--", "node", "app.js"])
        guard
            case .failure(let bothError) = Register.buildSpec(
                cmd: both.cmd, command: both.command, cwd: nil, healthcheckUrl: nil,
                name: both.name, port: nil)
        else {
            Issue.record("expected failure when both --cmd and -- <command> are passed")
            return
        }
        #expect(bothError.code == .usage)
        #expect(bothError.message == "pass --cmd or -- <command>, not both")
    }

    @Test func registerHealthcheckUrlBuildsHTTPHealthcheckAndValidatesInput() throws {
        let absolute = try Register.parse([
            "--name", "api", "--port", "3000", "--healthcheck-url", "http://api.localhost:3000/health",
            "--", "bun", "dev",
        ])
        let absoluteSpec = try Register.buildSpec(
            cmd: absolute.cmd, command: absolute.command, cwd: nil,
            healthcheckUrl: absolute.healthcheckUrl, name: absolute.name, port: absolute.port
        ).get()
        #expect(
            absoluteSpec.healthcheck
                == HealthCheckSpec(type: .http, url: "http://api.localhost:3000/health"))

        let relativeWithPort = try Register.parse([
            "--name", "api", "--port", "3000", "--healthcheck-url", "/health", "--", "bun", "dev",
        ])
        let relativeSpec = try Register.buildSpec(
            cmd: relativeWithPort.cmd, command: relativeWithPort.command, cwd: nil,
            healthcheckUrl: relativeWithPort.healthcheckUrl, name: relativeWithPort.name,
            port: relativeWithPort.port
        ).get()
        #expect(relativeSpec.healthcheck == HealthCheckSpec(type: .http, url: "/health"))

        for (url, port) in [("", 3000 as Int?), ("not-a-url", 3000), ("/health", nil)] {
            guard
                case .failure(let error) = Register.buildSpec(
                    cmd: [], command: ["bun", "dev"], cwd: nil, healthcheckUrl: url,
                    name: "api", port: port)
            else {
                Issue.record("expected --healthcheck-url refusal for '\(url)' with port \(String(describing: port))")
                continue
            }
            #expect(error.code == .usage)
        }
    }

    @Test func configInitAcceptsPostTerminatorAndCmdAndValidatesPairing() throws {
        let bare = try ConfigInit.parse([])
        #expect(
            try ConfigInit.resolveExtraSpec(
                cmd: bare.cmd, command: bare.command, name: bare.name, port: bare.port
            ).get() == nil)

        let post = try ConfigInit.parse(["--name", "x", "--port", "4000", "--", "tool", "--", "sh"])
        #expect(
            try ConfigInit.resolveExtraSpec(
                cmd: post.cmd, command: post.command, name: post.name, port: post.port
            ).get() == ServerSpec(command: ["tool", "--", "sh"], name: "x", port: 4000))

        let legacy = try ConfigInit.parse(["--name", "x", "--cmd", "tool", "--cmd", "serve"])
        #expect(
            try ConfigInit.resolveExtraSpec(
                cmd: legacy.cmd, command: legacy.command, name: legacy.name, port: legacy.port
            ).get() == ServerSpec(command: ["tool", "serve"], name: "x"))

        let noName = try ConfigInit.parse(["--", "tool", "serve"])
        guard
            case .failure(let noNameError) = ConfigInit.resolveExtraSpec(
                cmd: noName.cmd, command: noName.command, name: noName.name, port: noName.port)
        else {
            Issue.record("expected failure when command is given without --name")
            return
        }
        #expect(noNameError.code == .usage)

        let noCmd = try ConfigInit.parse(["--name", "x"])
        guard
            case .failure(let noCmdError) = ConfigInit.resolveExtraSpec(
                cmd: noCmd.cmd, command: noCmd.command, name: noCmd.name, port: noCmd.port)
        else {
            Issue.record("expected failure when --name is given without a command")
            return
        }
        #expect(noCmdError.code == .usage)

        let both = try ConfigInit.parse(["--name", "x", "--cmd", "a", "--", "b"])
        guard
            case .failure(let bothError) = ConfigInit.resolveExtraSpec(
                cmd: both.cmd, command: both.command, name: both.name, port: both.port)
        else {
            Issue.record("expected failure when both --cmd and -- <command> are given")
            return
        }
        #expect(bothError.code == .usage)
    }
}
