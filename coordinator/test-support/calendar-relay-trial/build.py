"""Build a private Imba relay pair without any account credentials."""
import json,re,uuid,zipfile,sys,os
from datetime import datetime,timezone,timedelta
from pathlib import Path

def chain(**steps):
    prev=None
    for name,a in steps.items():
        a['runAfter']={prev:['Succeeded']} if prev else {}
        prev=name
    return steps

def iff(expr,**steps):
    return dict(type='If',expression={'equals':['@'+expr,True]},actions=chain(**steps),**{'else':{'actions':{}}})

def call(op,params):
    return dict(type='OpenApiConnection',inputs={'authentication':"@parameters('$authentication')",'host':dict(apiId='/providers/Microsoft.PowerApps/apis/shared_office365',connectionName='shared_office365',operationId=op),'parameters':params})

def graph(uri,method='GET',body=None,match=None):
    p=dict(Uri='https://graph.microsoft.com/v1.0/me/'+uri,Method=method,ContentType='application/json')
    if method=='GET':p['CustomHeader1']='Prefer: outlook.body-content-type="text", outlook.timezone="UTC"'
    if body:p['Body']=json.dumps(body,separators=(',',':'))
    if match:p['CustomHeader1']='If-Match: '+match
    return call('HttpRequest',p)

def select(source,expr):
    return dict(type='Select',inputs={'from':'@'+source,'select':'@'+expr})

def where(source,expr):
    return dict(type='Query',inputs={'from':'@'+source,'where':'@'+expr})

def compose(expr):
    return dict(type='Compose',inputs='@'+expr)

def each(expr,**steps):
    return {'type':'Foreach','foreach':'@'+expr,'actions':chain(**steps),'runtimeConfiguration':{'concurrency':{'repetitions':1}}}

def allof(*args):return 'and('+','.join(args)+')'
def eq(a,b):return 'equals('+a+','+b+')'
def field(s):return "item()?['"+s+"']"
def val(step):return "body('"+step+"')['value']"
def first(step):return 'first('+val(step)+')'
def literal(s):return "'"+s+"'"
def fmt(s):return "formatDateTime("+s+",'yyyy-MM-ddTHH:mm:ssZ')"
def valid_email(v):
    return bool(re.fullmatch(r'[a-z0-9][a-z0-9._+-]*@[a-z0-9.-]+\.[a-z]{2,}',v))
def build(c):
    g,u,tag,marker=c['google'],c['peer'],c['tag'],c['marker']
    if not valid_email(g) or not valid_email(u) or g==u:raise ValueError('account')
    domain=c.get('signingDomain',u.split('@')[1])
    if not re.fullmatch(r'[a-z0-9-]+(?:[.][a-z0-9-]+)+',domain) or not ('.'+u.split('@')[1]).endswith('.'+domain):
        raise ValueError('signing domain')
    if not re.fullmatch('IC[a-f0-9]{24}',tag) or not re.fullmatch('[a-f0-9]{32}',marker):raise ValueError('pair')
    if type(c['primary'])!=bool or type(c['enabled'])!=bool or not c['enabled']:raise ValueError('disabled')
    if c['primary'] or c.get('label')!='Imba Cloud Test 1412':raise ValueError('trial only')
    if not re.fullmatch(r'[a-z0-9_-]{10,128}@group.calendar.google.com',c['calendar']):raise ValueError('calendar')
    if not 1<=len(c['slots'])<=4:raise ValueError('slots')
    now=datetime.now(timezone.utc)
    for slot in c['slots']:
        if not re.fullmatch(r'[0-9T:-]{19}Z/[0-9T:-]{19}Z',slot):raise ValueError('time')
        a,b=[datetime.strptime(t,'%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=timezone.utc) for t in slot.split('/')]
        if not (now<a<b<now+timedelta(days=20) and b-a<=timedelta(hours=1)):raise ValueError('range')
    if not c['primary'] and (not c['calendar'].endswith('@group.calendar.google.com') or not re.fullmatch('[A-Za-z0-9_=+-]{20,512}',c['outlookId'])):raise ValueError('scope')
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z',c['until']):raise ValueError('expiry')
    if not now<datetime.fromisoformat(c['until'].replace('Z','+00:00'))<=now+timedelta(hours=3):raise ValueError('expiry')
    discover=c['outlookId']=='DeferredBindingOnServer'
    target="@{encodeUriComponent(first(body('Target'))['id'])}" if discover else c['outlookId']
    base='calendars/'+target+'/'
    active="less(ticks(utcNow()),ticks('"+c['until']+"'))"
    timer={'type':'Recurrence','recurrence':{'frequency':'Minute','interval':5},'conditions':[{'expression':'@'+active}],'runtimeConfiguration':{'concurrency':{'runs':1}}}
    view=base+"calendarView?startDateTime=@{formatDateTime(utcNow(),'yyyy-MM-ddTHH:mm:ssZ')}&endDateTime=@{formatDateTime(addDays(utcNow(),21),'yyyy-MM-ddTHH:mm:ssZ')}&$top=1000&$select=id,start,end,isCancelled,isAllDay,showAs,isOrganizer,responseStatus,transactionId,type,sensitivity"
    def mail(folder,part,fields):
        sort='receivedDateTime' if folder=='inbox' else 'sentDateTime'
        return graph('mailFolders/'+folder+'/messages?$select='+fields+','+sort+'&$filter='+sort+" ge @{formatDateTime(addDays(utcNow(),-1),'yyyy-MM-ddTHH:mm:ssZ')} and startswith(subject,'"+tag+part+" ')&$orderby="+sort+" desc&$top="+("25" if folder=="inbox" else "1"))
    own="startsWith(coalesce(item()?['transactionId'],''),'"+marker+"-')"
    start="item()['start']['dateTime']"
    end="item()['end']['dateTime']"
    key="concat("+fmt(start)+",'/ ', "+fmt(end)+")"
    key=key.replace('/ ','/')
    busy=allof('not('+own+')',"equals(item()?['isCancelled'],false)","equals(item()?['isAllDay'],false)","not(equals(item()?['showAs'],'free'))","not(contains(createArray('declined','notResponded'),item()?['responseStatus']?['response']))","lessOrEquals(sub(ticks("+end+"),ticks("+start+")),1728000000000)")
    send=call('SendEmailV2',{'emailMessage/To':g,'emailMessage/Subject':tag+"O @{formatDateTime(utcNow(),'yyyy-MM-ddTHH:mm:ssZ')}",'emailMessage/Body':"<p>IMBA1:@{outputs('Payload')}:END</p>"})
    send['inputs']['retryPolicy']={'type':'none'}
    last=first('Previous')
    same="contains(coalesce("+last+"?['body']?['content'],''),concat('IMBA1:',outputs('Payload'),':END'))"
    notify=iff("or(empty("+val('Previous')+"),less(ticks(coalesce("+last+"?['sentDateTime'],'2000-01-01T00:00:00Z')),ticks(addHours(utcNow(),-6))),not("+same+"))",Send=send)
    item="items('RemoveOld')"
    # Re-read this one marked block before DELETE. A freshly edited block is never removed.
    path=base+"events/@{encodeUriComponent("+item+"['id'])}"
    check="body('Review')"
    safe=allof(eq(check+"?['transactionId']",item+"?['transactionId']"),eq(check+"?['@odata.etag']",item+"?['@odata.etag']"),"not(empty("+check+"?['@odata.etag']))",eq(check+"?['subject']","'Ocupado'"),eq(check+"?['isOrganizer']",'true'),eq(check+"?['sensitivity']","'private'"),eq(check+"?['type']","'singleInstance'"),eq(check+"?['showAs']","'busy'"),"empty("+check+"?['attendees'])","empty("+check+"?['location']?['displayName'])","empty(trim(coalesce("+check+"?['bodyPreview'],'')))",eq(check+"?['hasAttachments']","false"),eq(check+"?['isOnlineMeeting']",'false'),active)
    remove=each("take(body('Stale'),20)",Review=graph(path+'?$select=id,transactionId,subject,isOrganizer,sensitivity,type,showAs,attendees,location,bodyPreview,hasAttachments,isOnlineMeeting'),Unchanged=iff(safe,Delete=graph(path,'DELETE',match="@{body('Review')['@odata.etag']}")))
    block=dict(subject='Ocupado',start=dict(dateTime="@{substring(item(),0,19)}",timeZone='UTC'),end=dict(dateTime="@{substring(item(),21,19)}",timeZone='UTC'),sensitivity='private',isReminderOn=False,showAs='busy',transactionId=marker+"-@{replace(item(),'/','-')}-@{outputs('Revision')}")
    add=each("take(body('Missing'),20)",Create=graph(base+'events','POST',block))
    packet="last(sort("+val('Inbox')+",'subject'))"
    auth="toLower(replace(replace(first(body('Auth'))['value'],decodeUriComponent('%0D'),' '),decodeUriComponent('%0A'),' '))"
    trusted=allof("contains("+auth+",'dmarc=pass')","contains(concat("+auth+",';'),'header.from="+g.split('@')[1]+";')",eq("toLower("+packet+"['from']['emailAddress']['address'])",literal(g)))
    content=packet+"['body']['content']"
    # Microsoft filters mail by delivery date. Delayed older messages may not replace newer receipts.
    revision="substring("+packet+"['subject'],"+str(len(tag)+2)+",20)"
    k0="substring(item(),0,20)";k1="substring(item(),21,20)"
    allowed="json('"+json.dumps(c['slots'],separators=(',',':'))+"')"
    valid=allof("contains("+allowed+",item())","equals(length(item()),41)","equals(substring(item(),20,1),'/')",eq(k0,fmt(k0)),eq(k1,fmt(k1)),"less(ticks("+k0+"),ticks("+k1+"))","lessOrEquals(sub(ticks("+k1+"),ticks("+k0+")),1728000000000)","less(ticks("+k0+"),ticks(addDays(utcNow(),22)))","greater(ticks("+k0+"),ticks(addDays(utcNow(),-3)))")
    managed=allof(own,"startsWith(item()['transactionId'],concat('"+marker+"-',replace("+key+",'/','-'),'-'))",eq(field('isOrganizer'),'true'),eq(field('sensitivity'),"'private'"),eq(field('type'),"'singleInstance'"))
    ready=allof(active,"equals(length(body('Invalid')),0)","lessOrEquals(length(outputs('State')),200)","greater(ticks(outputs('Revision')),ticks(addHours(utcNow(),-24)))","lessOrEquals(ticks(outputs('Revision')),ticks(addMinutes(utcNow(),2)))")
    apply=iff(ready,Live=where("outputs('State')","greater(ticks("+k1+"),ticks(utcNow()))"),Owned=where(val('View'),managed),Existing=select("body('Owned')",key),Stale=where("body('Owned')","or(not(contains(body('Live'),"+key+")),contains(body('Times'),"+key+"))"),Missing=where("union(body('Live'),body('Live'))","not(contains(union(body('Existing'),body('Times')),item()))"),RemoveOld=remove,AddNew=add)
    incoming=iff(trusted,Revision=compose(revision),State=compose("json(base64ToString(first(split(last(split("+content+",'IMBA1:')),':END'))))"),Invalid=where("outputs('State')",'not('+valid+')'),Apply=apply)
    accept=iff("not(empty("+val('Inbox')+"))",Auth=where(packet+"['internetMessageHeaders']","equals(toLower(item()?['name']),'authentication-results')"),HasAuth=iff("not(empty(body('Auth')))",Trusted=incoming))
    complete=allof("empty(body('Unexpected'))","empty(body('View')?['@odata.nextLink'])","lessOrEquals(length(body('Times')),200)",active)
    actions=chain(View=graph(view),Busy=where(val('View'),busy),Times=select("body('Busy')",key),Unexpected=where("body('Times')","not(contains("+allowed+",item()))"),Complete=iff(complete,Payload=compose("base64(string(sort(union(body('Times'),body('Times')))))"),Previous=mail('sentitems','O','subject,body'),Publish=notify,Inbox=mail('inbox','G','subject,body,from,internetMessageHeaders'),Accept=accept))
    # Merge ownership and selection in one condition. Power Automate allows eight levels.
    if discover:
        match=allof(eq(field('name'),literal(c['label'])),eq(field('canEdit'),'true'),
                    eq(field('isDefaultCalendar'),'false'),eq("toLower(coalesce(item()?['owner']?['address'],''))",literal(u)))
        gate=iff(allof("equals(length(body('Target')),1)","empty(body('Calendars')?['@odata.nextLink'])"))
        gate['actions']=actions
        return timer,chain(Calendars=graph('calendars?$select=id,name,canEdit,isDefaultCalendar,owner&$top=100'),
                           Target=where(val('Calendars'),match),RunTrial=gate)
    scoped=iff(allof(eq("body('Scope')?['name']",literal(c['label'])),eq("body('Scope')?['canEdit']",'true'),eq("body('Scope')?['isDefaultCalendar']",'false'),eq("toLower(body('Scope')?['owner']?['address'])",literal(u))))
    scoped['actions']=actions
    return timer,chain(Scope=graph(base.rstrip('/')+'?$select=name,owner,canEdit,isDefaultCalendar'),Trial=scoped)
