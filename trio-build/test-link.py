"""Run the actual observer against a recording transport with no Apple or network dependencies."""
from pathlib import Path
import tempfile
import subprocess as sp
source = (Path(__file__).parent/'TrioGlooko.swift').read_text(encoding="utf-8")
head = source[source.index('@MainActor'):source.index('struct TrioGlookoSettings:')]
head=head.replace('@Published ','').replace(': ObservableObject','').replace(', .completeFileProtectionUntilFirstUserAuthentication','')
a=head.index('    private var queueURL')
b=head.index('    private static func make()',a)
head=head[:a]+'    private var queueURL: URL { URL(fileURLWithPath: "test-queue.json") }\n'+head[b:]
stub = r'''
import Foundation
enum Kind { case bolus,tempBasal,basal,suspend }
enum Unit { case units,unitsPerHour }
public struct DoseEntry {
 var unitsPerHour: Double { precondition(unit == .unitsPerHour); return value }
 let type: Kind
 let startDate,endDate: Date
 let value: Double
 let unit: Unit
 let deliveredUnits: Double?
 var syncIdentifier: String? = nil
 var automatic: Bool? = nil
 var manuallyEntered=false
 var isMutable=false
}
struct NewPumpEvent { let dose: DoseEntry? }
enum GlookoAPIError: Error { case twoFactorRequired }
class GlookoService {
 enum Region { case eu }
 enum Variant { case classic }
 struct Config { var variant=Variant.classic;var classicRegion=Region.eu;var id="lab" }
 var configuration=Config()
 var isAuthenticated=true
 var rawState:[String:Any] { [:] }
 init(hostIdentifier:String,hostVersion:String){}
 init?(rawState:[String:Any]){return nil}
 func connectClassic(email:String,password:String) async throws{}
 func verifyClassicTwoFactor(code:String) async throws{}
 func signOut(){}
 static var bol:[DoseEntry]=[]
 static var bas:[DoseEntry]=[]
 func uploadPumpSnapshot(basal:[DoseEntry],boluses:[DoseEntry],carbs:[Int],now:Date,completion:@escaping(Result<Bool,Error>)->Void){
  precondition(carbs.isEmpty)
  Self.bol += boluses; Self.bas += basal
  completion(.success(true))
 }
}
'''
checks = r'''
@main struct Tests {
 @MainActor static func main() async {
  let link=TrioGlookoLink.shared
  link.disconnect()
  await link.login("","","")
  let now=Date()
  let h=Date(timeIntervalSince1970:floor(now.timeIntervalSince1970/3600)*3600-7200)
  func dose(_ id:String,_ units:Double?,_ kind:Kind = .bolus,_ offset:Double=0,_ duration:Double=60)->DoseEntry {
   DoseEntry(type:kind,startDate:h.addingTimeInterval(offset),endDate:h.addingTimeInterval(offset+duration),value:99,unit:.units,deliveredUnits:units,syncIdentifier:id,automatic:true)
  }
  let correct=dose("one",0.15)
  var mutable=correct; mutable.isMutable=true
  var manual=correct; manual.manuallyEntered=true
  func events(_ doses:[DoseEntry])->[NewPumpEvent]{doses.map{NewPumpEvent(dose:$0)}}
  link.observe(events([correct]))
  precondition(GlookoService.bol.isEmpty)
  link.activate()
  link.observe(events([correct]))
  precondition(GlookoService.bol.isEmpty)
  link.testStart(h)
  link.observe(events([manual,mutable,dose("",1),dose("nil",nil),dose("bad",Double.nan),dose("zero",0),dose("future",1,.bolus,86400),dose("gap",1,.basal,3600,600)]))
  precondition(GlookoService.bol.isEmpty && GlookoService.bas.isEmpty)
  let pair=[dose("a",0.1,.tempBasal,0,1800),dose("b",0.3,.tempBasal,1800,1800)]
  link.observe(events([correct,correct]+pair))
  while link.busy { await Task.yield() }
  link.observe(events([correct]+pair))
  precondition(GlookoService.bol.count==1 && GlookoService.bol[0].value==0.15)
  precondition(GlookoService.bas.count==1 && abs(GlookoService.bas[0].value-0.4)<0.00001)
  let summary=GlookoHourlyBasal.hours(from:GlookoService.bas,now:now)
  precondition(summary.count==1 && summary[0].units==0.4 && summary[0].start==h)
  let dto=GKInsulin(guid:"test",timestamp:"test",value:GlookoService.bol[0].value,insulinType:.bolus,automatic:true,source:"Trio",syncTimestamp:"test")
  do {
    let data=try JSONEncoder().encode(dto)
    let obj=try JSONSerialization.jsonObject(with:data) as? [String:Any]
    precondition(obj?["name"] as? String == "Trio automatic bolus")
    precondition(obj?["value"] as? Double == 0.15 && obj?["pumpGuid"] is NSNull)
  } catch { fatalError("encoding failed") }
  link.observe(events([dose("one",0.2)]))
  precondition(link.fault && !link.enabled)
  link.disconnect()
  await link.login("","","")
  link.activate()
  link.testStart(h)
  link.observe(events([correct,dose("rekeyed",0.15)]))
  precondition(link.fault && !link.enabled && GlookoService.bol.count==1)
  link.disconnect()
  await link.login("","","")
  link.activate()
  link.testStart(h)
  link.observe(events([dose("b1",0.12),dose("b2",0.12,.bolus,90)]))
  while link.busy { await Task.yield() }
  precondition(!link.fault && GlookoService.bol.count==3)
  link.disconnect()
  await link.login("","","")
  link.activate()
  let old=h.addingTimeInterval(-12*86400)
  var review=TrioGlookoLink.History()
  review.from=old
  review.until=h
  func historic(_ index:Int, _ amount:Double=0.1)->TrioGlookoLink.Record {
   let date=old.addingTimeInterval(Double(index)*60)
   let raw="bolus 0.1 "+ISO8601DateFormatter().string(from:date)
   let id=raw.utf8.map{String(format:"%02x",$0)}.joined()
   return TrioGlookoLink.Record(podID:id,date:date,end:date,amount:amount,automatic:index%2==0,bolus:true,until:h)!
  }
  for i in 0..<607 { review.add(historic(i)) }
  review.add(historic(0))
  precondition(review.micro==304 && review.boluses==303 && review.items.count==607)
  precondition(TrioGlookoLink.Record(podID:"external",date:old,end:old,amount:1,automatic:false,bolus:true,until:h)==nil)
  var bad=review
  bad.add(historic(0,0.05))
  link.submitReviewed(bad)
  precondition(bad.conflicts && GlookoService.bol.count==3)
  link.submitReviewed(review)
  while link.busy { await Task.yield() }
  precondition(GlookoService.bol.count==610)
  link.submitReviewed(review)
  while link.busy { await Task.yield() }
  precondition(GlookoService.bol.count==610)
  link.testStart(h)
  link.observe(events([dose("after",0.15)]))
  while link.busy { await Task.yield() }
  precondition(GlookoService.bol.count==611)
  link.disconnect()
  print("PASS: 607 synthetic historical boluses including SMB, rejected conflicts, replay and subsequent live event")
  print("PASS: re-keyed bolus blocked, equal doses at distinct times preserved")
  print("PASS: disabled, activation cutoff, mutable, manual, absent ID, absent units, NaN, zero, future, gap, deduplication, finalized units, hourly coverage, conflict")
 }
}
extension TrioGlookoLink { func testStart(_ t:Date){start=t} }
'''
kit=Path.cwd()/'upstream/GlookoServiceKit/GlookoServiceKit'
if not kit.exists(): kit=Path.cwd()/'Trio-1.0.2-lab/GlookoServiceKit/GlookoServiceKit'
stub+='\n'+(kit/'Domain/GlookoHourlyBasal.swift').read_text().replace('import LoopKit','')
stub+='\n'+(kit/'Data/Classic/GlookoClassicDTO.swift').read_text()+'\n'
with tempfile.TemporaryDirectory() as work:
    src=Path(work)/'Tests.swift'
    src.write_text(stub+head+checks,encoding='utf8')
    sp.run(['swiftc','-D','OFFLINE_TEST','-parse-as-library','-swift-version','5',str(src),'-o','check'],cwd=work,check=True)
    sp.run(['./check'],cwd=work,timeout=20,check=True)
