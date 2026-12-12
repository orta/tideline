import AppKit

// A write to a socket the daemon has closed must fail, not kill the app.
signal(SIGPIPE, SIG_IGN)

MainActor.assumeIsolated {
  let args = CommandLine.arguments
  let app = NSApplication.shared

  // Render with sample data and exit, for checking layouts without a daemon:
  //   Tideline --snapshot out.png [--dark] [--setup]
  //   Tideline --snapshot-settings out.png [--dark] [--connected] [--slack]
  if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    Snapshot.render(to: args[i + 1], dark: args.contains("--dark"), setup: args.contains("--setup"))
    exit(0)
  }
  // Tideline --signal-check: unlocks Signal's database and prints its shape (tables, columns,
  // counts, JSON key names), never message text, names or numbers. macOS asks for the Keychain.
  if args.contains("--signal-check") {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      do {
        let shape = try SignalReader.shared.describe()
        let data = try JSONSerialization.data(
          withJSONObject: shape, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
      } catch {
        print("error: \(error.localizedDescription)")
      }
      done.signal()
    }
    done.wait()
    exit(0)
  }
  // Tideline --slack-check: reads Slack Desktop's cache and prints what it finds (counts and key
  // names), never names or message text. macOS may ask whether Tideline can read other apps' data.
  if args.contains("--slack-check") {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      do {
        let shape = try SlackReader.shared.describe()
        let data = try JSONSerialization.data(
          withJSONObject: shape, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
      } catch {
        print("error: \(error.localizedDescription)")
      }
      done.signal()
    }
    done.wait()
    exit(0)
  }
  // Tideline --native <method> ['<json params>']: calls the native bridge as a current would and
  // prints what it returns, for developing currents. It honours the choices made in Settings.
  if let i = args.firstIndex(of: "--native"), i + 1 < args.count {
    let method = args[i + 1]
    let params = i + 2 < args.count ? try? JSONSerialization.jsonObject(with: Data(args[i + 2].utf8)) : nil
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      do {
        let result = try await NativeBridge.call(["method": method, "params": params ?? [String: Any]()])
        let data = try JSONSerialization.data(
          withJSONObject: result ?? NSNull(), options: [.sortedKeys, .fragmentsAllowed])
        print(String(decoding: data, as: UTF8.self))
      } catch {
        FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
      }
      done.signal()
    }
    done.wait()
    exit(0)
  }
  if let i = args.firstIndex(of: "--snapshot-settings"), i + 1 < args.count {
    Snapshot.renderSettings(
      to: args[i + 1], dark: args.contains("--dark"), connected: args.contains("--connected"),
      slack: args.contains("--slack"))
    exit(0)
  }

  let delegate = AppDelegate()
  app.delegate = delegate
  app.setActivationPolicy(.accessory)
  app.run()
}
