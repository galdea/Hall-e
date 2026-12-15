from datetime import datetime,timedelta,timezone
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile
import json,unittest
from package import make
from build import build
def future(minutes):
    return (datetime.now(timezone.utc)+timedelta(minutes=minutes)).strftime('%Y-%m-%dT%H:%M:%SZ')
def setup(pair):
    return dict(primary=False, enabled=True, calendar=pair*20+'@group.calendar.google.com',
        outlookId=pair*32, label='Imba Cloud Test 1412',google=pair+'@example.org',peer=pair+'@example.edu',
        marker=pair*32,tag='IC'+pair*24,until=future(100), slots=[future(200)+'/'+future(210)])
class Check(unittest.TestCase):
    def test_isolation(self):
        with TemporaryDirectory() as tmp:
            for i,j in [('a','b'),('b','a')]:
                c=setup(i)
                out=Path(tmp)/i
                make(c,out)
                with ZipFile(out/'ImbaCalendar.zip') as z:
                    flow=z.read(next(n for n in z.namelist() if n.endswith('/definition.json'))).decode()
                script=(out/'Relay.gs').read_text()
                for body in [script,flow]:
                    for key in ['marker','tag','google','peer','outlookId']:
                        self.assertIn(c[key],body)
                        self.assertNotIn(setup(j)[key],body)
                self.assertNotIn('shared_google',flow)
                self.assertNotIn('shared_sftp',flow)
                self.assertIn('isDefaultCalendar',flow)
                self.assertIn('If-Match',flow)
                self.assertIn('Unexpected',flow)
                self.assertIn("last(sort(",flow)
    def test_discovery_depth_and_owner(self):
        def depth(actions):
            return max([0]+[1+depth(i['actions']) for i in actions.values() if 'actions' in i])
        for name in ['DeferredBindingOnServer','a'*32]:
            _,actions=build({**setup('a'),'outlookId':name})
            self.assertLessEqual(depth(actions),8)
            if name=='DeferredBindingOnServer':
                self.assertIn("owner",actions['Target']['inputs']['where'])
                self.assertIn("isDefaultCalendar",actions['Target']['inputs']['where'])
                self.assertIn("equals(length(body('Target')),1)",str(actions['RunTrial']['expression']))
                self.assertNotIn(name,str(actions))
    def test_scope(self):
        for patch in [dict(primary=True),dict(label='Calendar'),dict(enabled=False),dict(until=future(-1)),dict(until=future(240)),dict(calendar='primary'),dict(slots=[]),dict(outlookId='a/../b'),dict(slots=[future(30)+'/'+future(2)])]:
            with self.assertRaises(ValueError):build({**setup('a'),**patch})
if __name__=='__main__':unittest.main()
