import Foundation
import AppKit
import WebKit
// Instalirana aplikacija koristi isti projekat i podatke kao lokalni pokretač.
// Posle selidbe foldera stara putanja ne postoji: redom proba folder aplikacije, putanju koju je server poslednji upisao,
// putanju iz izgradnje, a ako nijedna nema server.mjs, pita korisnika gde je folder i pamti izbor.
let configDir=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/agent-desk")
func hasServer(_ url:URL) -> Bool {FileManager.default.fileExists(atPath:url.appendingPathComponent("server.mjs").path)}
func pathFrom(_ file:URL?) -> URL? {
 guard let file,let value=try? String(contentsOf:file,encoding:.utf8) else{return nil}
 let text=value.trimmingCharacters(in:.whitespacesAndNewlines)
 return text.isEmpty ? nil : URL(fileURLWithPath:text,isDirectory:true)
}
let project:URL = {
 let candidates=[Bundle.main.bundleURL.deletingLastPathComponent(),pathFrom(configDir.appendingPathComponent("project-path.txt")),pathFrom(Bundle.main.url(forResource:"project-path",withExtension:"txt"))].compactMap{$0}
 if let found=candidates.first(where:hasServer) {return found}
 let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.allowsMultipleSelection=false
 panel.message="Agent Desk folder je premešten. Izaberi folder u kome je server.mjs."
 while panel.runModal() == .OK, let chosen=panel.url {
  if hasServer(chosen) {
   try? FileManager.default.createDirectory(at:configDir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
   try? (chosen.path+"\n").write(to:configDir.appendingPathComponent("project-path.txt"),atomically:true,encoding:.utf8)
   return chosen
  }
 }
 exit(1)
}()
let address=URL(string:"http://127.0.0.1:4317")!
func execute(_ arguments:[String]) -> Int32 {
 let p=Process();p.executableURL=URL(fileURLWithPath:"/bin/launchctl");p.arguments=arguments;p.standardOutput=FileHandle.nullDevice;p.standardError=FileHandle.nullDevice
 do{try p.run();p.waitUntilExit();return p.terminationStatus}catch{return -1}
}
func available() async -> Bool {
 var req=URLRequest(url:address.appendingPathComponent("api/meta"));req.timeoutInterval=1
 guard let (_,r)=try? await URLSession.shared.data(for:req) else{return false}
 return (r as? HTTPURLResponse)?.statusCode==200
}
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
 var window:NSWindow!
 var web:WKWebView!
 var pendingChatId:String?
 // Druga kopija iste aplikacije (npr. /Applications i folder projekta) predaje čet prvoj i gasi se, da klik na obaveštenje ne otvori dva prozora.
 static let openChatNotice=Notification.Name("local.agent-desk.launcher.open-chat")
 var primary:NSRunningApplication?
 func applicationWillFinishLaunching(_ notification:Notification) {
  let me=NSRunningApplication.current
  primary=NSRunningApplication.runningApplications(withBundleIdentifier:Bundle.main.bundleIdentifier ?? "local.agent-desk.launcher")
   .filter{$0.processIdentifier != me.processIdentifier && !$0.isTerminated}
   .min{($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast)}
  if primary == nil {DistributedNotificationCenter.default().addObserver(self,selector:#selector(remoteOpenChat(_:)),name:Self.openChatNotice,object:nil)}
 }
 func handOver(_ chatId:String?){
  if let id=chatId {DistributedNotificationCenter.default().postNotificationName(Self.openChatNotice,object:id,userInfo:nil,deliverImmediately:true)}
  primary?.activate()
  NSApplication.shared.terminate(nil)
 }
 @objc nonisolated func remoteOpenChat(_ note:Notification){
  let id=note.object as? String
  Task{@MainActor in if let id {self.showChat(id)}else{self.window?.makeKeyAndOrderFront(nil);NSApplication.shared.activate(ignoringOtherApps:true)}}
 }
 func applicationDidFinishLaunching(_ notification:Notification) {
  // Adresa iz obaveštenja stiže posle pokretanja; kratko čekanje da se i ona preda prvoj kopiji.
  if primary != nil {DispatchQueue.main.asyncAfter(deadline:.now()+0.5){self.handOver(nil)};return}
  let menu=NSMenu(),appMenu=NSMenu(),appItem=NSMenuItem()
  let settings=NSMenuItem(title:"Podešavanja…",action:#selector(openSettings),keyEquivalent:",");settings.target=self;appMenu.addItem(settings);appMenu.addItem(.separator())
  appMenu.addItem(withTitle:"Zatvori Agent Desk",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
  appItem.submenu=appMenu;menu.addItem(appItem)
  let edit=NSMenu(title:"Uređivanje"),editItem=NSMenuItem(title:"Uređivanje",action:nil,keyEquivalent:"")
  for (title,action,key) in [("Poništi","undo:","z"),("Iseci","cut:","x"),("Kopiraj","copy:","c"),("Nalepi","paste:","v"),("Izaberi sve","selectAll:","a")] {edit.addItem(withTitle:title,action:NSSelectorFromString(action),keyEquivalent:key)}
  editItem.submenu=edit;menu.addItem(editItem)
  let view=NSMenu(title:"Prikaz"),viewItem=NSMenuItem(title:"Prikaz",action:nil,keyEquivalent:"")
  let reload=NSMenuItem(title:"Osveži",action:#selector(refresh),keyEquivalent:"r");reload.target=self;view.addItem(reload);view.addItem(.separator())
  // Cmd ili Ctrl sa +/-/0 menja veličinu interfejsa; drugi redovi su skriveni, samo za prečice.
  for (title,action,keys) in [("Uvećaj",#selector(zoomIn),["+","="]),("Umanji",#selector(zoomOut),["-"]),("Stvarna veličina",#selector(zoomReset),["0"])] {
   for (index,key) in keys.enumerated() {
    for mask in [NSEvent.ModifierFlags.command,.control] {
     let item=NSMenuItem(title:title,action:action,keyEquivalent:key);item.target=self;item.keyEquivalentModifierMask=mask
     if index>0 || mask == .control {item.isHidden=true;item.allowsKeyEquivalentWhenHidden=true}
     view.addItem(item)
    }
   }
  }
  viewItem.submenu=view;menu.addItem(viewItem)
  NSApplication.shared.mainMenu=menu
  let config=WKWebViewConfiguration()
  config.userContentController.add(self,name:"copyText")
  config.userContentController.addUserScript(WKUserScript(source:"Object.defineProperty(navigator, 'clipboard', {value: {writeText: async text => window.webkit.messageHandlers.copyText.postMessage(String(text))}, configurable: true});",injectionTime:.atDocumentStart,forMainFrameOnly:true))
  web=WKWebView(frame:.zero,configuration:config);web.uiDelegate=self;web.navigationDelegate=self
  web.setValue(false,forKey:"drawsBackground")
  let savedZoom=UserDefaults.standard.double(forKey:"pageZoom");if savedZoom>0 {web.pageZoom=savedZoom}
  window=NSWindow(contentRect:NSRect(x:0,y:0,width:1180,height:800),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
  window.title="Agent Desk";window.minSize=NSSize(width:440,height:400);window.contentView=web
  if let screen=NSScreen.main {window.setFrame(screen.visibleFrame,display:true)}else{window.center()}
  window.makeKeyAndOrderFront(nil)
  NSApplication.shared.activate(ignoringOtherApps:true)
  web.loadHTMLString("<html style='background:#111;color:#ddd;font:16px system-ui'><body style='display:grid;place-items:center;height:90vh'>Povezivanje…</body></html>",baseURL:nil)
  Task { await startServer() }
 }
 func application(_ application:NSApplication,open urls:[URL]) {
  guard let url=urls.first,url.scheme=="agentdesk",url.host=="chat" else{return}
  let id=url.lastPathComponent
  guard !id.isEmpty,id.range(of:"^[A-Za-z0-9_-]+$",options:.regularExpression) != nil else{return}
  if primary != nil {handOver(id);return}
  showChat(id)
 }
 func showChat(_ id:String){
  pendingChatId=id
  window?.makeKeyAndOrderFront(nil);NSApplication.shared.activate(ignoringOtherApps:true)
  if web?.url?.host=="127.0.0.1" {openPendingChat()}
 }
 func openPendingChat(){
  guard let id=pendingChatId else{return}
  let encoded=String(data:try! JSONSerialization.data(withJSONObject:id,options:.fragmentsAllowed),encoding:.utf8)!
  web.evaluateJavaScript("if(window.openNotificationChat){window.openNotificationChat(\(encoded));true}else{false}"){result,error in
   if error==nil,(result as? Bool)==true {self.pendingChatId=nil}
  }
 }
 func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!){openPendingChat()}
 func openInitialPage(){
  var parts=URLComponents(url:address,resolvingAgainstBaseURL:false)!
  if let id=pendingChatId {parts.fragment="chat="+id}
  web.load(URLRequest(url:parts.url!))
 }
 @objc func openSettings(){web.evaluateJavaScript("if(!document.querySelector('dialog[open]'))document.querySelector('#defaults-open')?.click();",completionHandler:nil)}
 @objc func refresh(){web.reload()}
 func setZoom(_ value:Double){
  let zoom=min(2,max(0.5,(value*10).rounded()/10))
  web.pageZoom=zoom;UserDefaults.standard.set(zoom,forKey:"pageZoom")
 }
 @objc func zoomIn(){setZoom(web.pageZoom+0.1)}
 @objc func zoomOut(){setZoom(web.pageZoom-0.1)}
 @objc func zoomReset(){setZoom(1)}
 func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {true}
 func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {window?.makeKeyAndOrderFront(nil);return true}
 func userContentController(_ userContentController:WKUserContentController,didReceive message:WKScriptMessage) {
  guard message.frameInfo.isMainFrame,message.frameInfo.securityOrigin.host=="127.0.0.1",let text=message.body as? String else{return}
  NSPasteboard.general.clearContents();NSPasteboard.general.setString(text,forType:.string)
 }
 func webView(_ webView:WKWebView,runOpenPanelWith parameters:WKOpenPanelParameters,initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping ([URL]?)->Void) {
  let panel=NSOpenPanel();panel.allowsMultipleSelection=parameters.allowsMultipleSelection;panel.canChooseDirectories=parameters.allowsDirectories;panel.canChooseFiles=true
  panel.beginSheetModal(for:window){result in completionHandler(result == .OK ? panel.urls:nil)}
 }
 func webView(_ webView:WKWebView,createWebViewWith configuration:WKWebViewConfiguration,for navigationAction:WKNavigationAction,windowFeatures:WKWindowFeatures)->WKWebView? {
  if let url=navigationAction.request.url {NSWorkspace.shared.open(url)};return nil
 }
 func webView(_ webView:WKWebView,decidePolicyFor navigationAction:WKNavigationAction,decisionHandler:@escaping (WKNavigationActionPolicy)->Void) {
  guard let url=navigationAction.request.url else{decisionHandler(.cancel);return}
  if url.host=="127.0.0.1" && url.port==4317 || url.scheme=="about" {decisionHandler(.allow)}
  else {if navigationAction.navigationType == .linkActivated {NSWorkspace.shared.open(url)};decisionHandler(.cancel)}
 }
}
func startServer() async {

 if !(await available()) {
  let fm=FileManager.default,home=fm.homeDirectoryForCurrentUser
  let config=home.appendingPathComponent(".config/agent-desk"),data=project.appendingPathComponent("data")
  try? fm.createDirectory(at:config,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]);try? fm.createDirectory(at:data,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
  guard let node=["/opt/homebrew/bin/node","/usr/local/bin/node"].first(where:{fm.isExecutableFile(atPath:$0)}) else { await MainActor.run {let alert=NSAlert();alert.messageText="Node nije pronađen.";alert.runModal();NSApplication.shared.terminate(nil)};return }
  let plist:[String:Any]=["Label":"local.agent-desk.server","ProgramArguments":[node,project.appendingPathComponent("server.mjs").path],"WorkingDirectory":project.path,"RunAtLoad":true,"KeepAlive":false,"EnvironmentVariables":["PATH":"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:"+home.appendingPathComponent(".local/bin").path+":"+home.appendingPathComponent(".grok/bin").path],"StandardOutPath":data.appendingPathComponent("server.log").path,"StandardErrorPath":data.appendingPathComponent("server.log").path]
  let file=config.appendingPathComponent("server-launch.plist")
  let domain="gui/\(getuid())"
  // Ako je servis učitan sa starom putanjom (npr. posle selidbe foldera), kickstart bi pokrenuo nepostojeći server.mjs: prvo ga ukloni.
  if let bytes=try? PropertyListSerialization.data(fromPropertyList:plist,format:.xml,options:0){
   if (try? Data(contentsOf:file)) != bytes {_ = execute(["bootout",domain+"/local.agent-desk.server"])}
   try? bytes.write(to:file,options:.atomic);try? fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
  }
  if execute(["bootstrap",domain,file.path]) != 0 {_ = execute(["kickstart",domain+"/local.agent-desk.server"])}
 }
 var ready=false
 for _ in 0..<60 {if await available(){ready=true;break};try? await Task.sleep(for:.milliseconds(250))}
 let isReady=ready
 await MainActor.run {
  if isReady {delegate.openInitialPage()}
  else {let alert=NSAlert();alert.messageText="Agent Desk nije pokrenut.";alert.informativeText="Proveri data/server.log.";alert.runModal();NSApplication.shared.terminate(nil)}
 }
}
let delegate=MainActor.assumeIsolated { AppDelegate() }
NSApplication.shared.setActivationPolicy(.regular)
NSApplication.shared.delegate=delegate
NSApplication.shared.run()
