"""Generate the three private installation files locally, outside the repo."""
from pathlib import Path
import json,uuid,zipfile,os,sys
from build import build

def make(c,out):
    timer,steps=build(c)
    out=Path(out)
    out.mkdir(mode=0o700,parents=True,exist_ok=False)
    def uid():return str(uuid.uuid4())
    flow,api,link=uid(),uid(),uid()
    base='Microsoft.Flow/flows/'+flow+'/'
    title='Imba Context Calendar Relay '+c['tag'][-6:]
    connector='/providers/Microsoft.PowerApps/apis/shared_office365'
    resources={
        flow:dict(configurableBy='User',creationType='New',dependsOn=[api,link],details={'displayName':title},hierarchy='Root',suggestedCreationType='New',type='Microsoft.Flow/flows'),
        api:dict(configurableBy='System',dependsOn=[],details={'displayName':'Office 365 Outlook'},hierarchy='Child',id=connector,name='shared_office365',suggestedCreationType='Existing',type='Microsoft.PowerApps/apis'),
        link:dict(configurableBy='User',creationType='Existing',dependsOn=[api],details={'displayName':'Office 365 Outlook'},hierarchy='Child',suggestedCreationType='Existing',type='Microsoft.PowerApps/apis/connections')}
    definition={'$schema':'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#','contentVersion':'1.0.0.0','parameters':{'$authentication':dict(defaultValue={},type='SecureObject'),'$connections':dict(defaultValue={},type='Object')},'triggers':{'Timer':timer},'actions':steps}
    props=dict(apiId='/providers/Microsoft.PowerApps/apis/shared_logicflows',connectionReferences={'shared_office365':dict(apiName='shared_office365',connectionName='select-during-import',id=connector,isProcessSimpleApiReferenceConversionAlreadyDone=False,source='Embedded',tier='NotSpecified')},definition=definition,displayName=title,flowFailureAlertSubscribed=True,isManaged=False)
    files={'manifest.json':dict(details=dict(createdTime='2026-12-14T00:00:00Z',creator='',description='Paired availability only. End '+c['until'],displayName=title,packageTelemetryId=uid(),sourceEnvironment=''),resources=resources,schema='1.0'),'Microsoft.Flow/flows/manifest.json':dict(flowAssets={'assetPaths':[flow]},packageSchemaVersion='1.0'),base+'apisMap.json':{'shared_office365':api},base+'connectionsMap.json':{'shared_office365':link},base+'definition.json':dict(id='/providers/Microsoft.Flow/flows/'+flow,name=flow,properties=props,type='Microsoft.Flow/flows')}
    with zipfile.ZipFile(out/'ImbaCalendar.zip','w',zipfile.ZIP_DEFLATED) as z:
        for n,d in files.items():z.writestr(n,json.dumps(d))
    scope='https://www.googleapis.com/auth/'
    manifest=dict(timeZone='America/Santiago',runtimeVersion='V8',exceptionLogging='NONE',dependencies={'enabledAdvancedServices':[dict(userSymbol='Gmail',serviceId='gmail',version='v1'),dict(userSymbol='Calendar',serviceId='calendar',version='v3')]},oauthScopes=[scope+x for x in ('gmail.readonly','script.send_mail','calendar.calendarlist.readonly','calendar.events.owned','script.scriptapp','script.external_request')])
    (out/'appsscript.json').write_text(json.dumps(manifest,indent=2))
    source=Path(__file__).with_name('Relay.gs').read_text()
    (out/'Relay.gs').write_text(source.replace('/*CONFIG*/null',json.dumps(c)))
if __name__=='__main__':
    os.umask(0o077)
    cfg=json.loads(Path(sys.argv[1]).read_text())
    cfg.update(marker=uuid.uuid4().hex,tag='IC'+uuid.uuid4().hex[:24])
    make(cfg,sys.argv[2])
