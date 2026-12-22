import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('configure', Path(__file__).resolve().parents[1]/'lib/configure.py')
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)


class ConfigTests(unittest.TestCase):
    def session(self, fn, answers, command):
        with patch.object(c, 'ask', side_effect=answers), patch.object(c, 'run', side_effect=command):
            fn()

    def test_clocks(self):
        for mode, old, new in [('timezone','Etc/UTC','Asia/Shanghai'),('ntp','no','yes')]:
            state = [old]
            def cmd(tool, op, *args):
                self.assertEqual(tool, 'timedatectl')
                if op=='list-timezones': return 'Etc/UTC\nAsia/Shanghai'
                if op=='show': return 'yes' if 'CanNTP' in args else state[0]
                self.assertEqual(op, 'set-'+mode)
                state[0]=args[0]
            # 回答 n 是「取消」，必须显式报 Cancelled，不能默默返回成功。
            with self.assertRaises(c.Cancelled):
                self.session(lambda:c.clock(mode), [new,'n'], cmd)
            self.assertEqual(state,[old])
            self.session(lambda:c.clock(mode), [new,'y'], cmd)
            self.assertEqual(state,[new])

    def test_dot_partial_failure(self):
        state={'dns':'192.0.2.1','dnsovertls':'no'}
        def cmd(tool,*args):
            if tool=='ip': return ''
            key,dev,*vals=args
            if vals:
                state[key]=' '.join(vals)
                if '#' in state[key]: raise ValueError('injected partial change')
            return 'Link 2 (eth1): '+state[key]
        with self.assertRaises(ValueError):
            self.session(c.dot,['eth1','192.0.2.2#resolver.example','y'],cmd)
        self.assertEqual(state,{'dns':'192.0.2.1','dnsovertls':'no'})

    def test_bbr(self):
        state=['cubic']
        def cmd(tool, op, arg):
            if 'available' in arg: return 'cubic bbr'
            if op=='-w': state[0]=arg.split('=')[1]
            return state[0]
        self.session(c.bbr,['y'],cmd)
        self.assertEqual(state,['bbr'])
        with self.assertRaises(c.Refused):
            self.session(c.bbr,[],lambda *args:'cubic')

    def test_bbr_without_native_support_points_to_bbr3(self):
        """内核没有 bbr 时不能静默降级，必须拒绝并指向 BBRv3 入口。"""
        def cmd(tool, *args):
            if tool == 'uname': return '6.1.0-13-amd64'
            if any('available' in str(a) for a in args): return 'cubic reno'
            return 'cubic'
        with self.assertRaises(c.Refused) as raised:
            self.session(c.bbr, [], cmd)
        message = str(raised.exception)
        self.assertIn('不支持原生 BBR', message)
        self.assertIn('net/bbr3.sh', message)
        self.assertIn('6.1.0-13-amd64', message)
        self.assertIn('cubic reno', message)

    def test_bbr_rollback(self):
        import contextlib, io
        for failure in ("setter", "readback", "rollback"):
            state=["cubic"]
            writes=[]
            def cmd(tool, op, arg):
                if "available" in arg: return "cubic bbr"
                if op=="-n": return state[0]
                value=arg.split("=")[1]
                writes.append(value)
                if value=="bbr":
                    state[0]="reno" if failure=="readback" else "bbr"
                    if failure!="readback": raise ValueError("partial setter")
                elif failure=="rollback": raise ValueError("restore failed")
                else: state[0]=value
            err=io.StringIO()
            with contextlib.redirect_stderr(err), self.assertRaises(ValueError):
                self.session(c.bbr,["y"],cmd)
            self.assertEqual(writes,["bbr","cubic"])
            self.assertEqual("回滚未验证" in err.getvalue(),failure=="rollback")
            if failure!="rollback": self.assertEqual(state,["cubic"])

    def test_tfo(self):
        state=['0']
        def cmd(tool,op,arg):
            if op=='-w': state[0]=arg.split('=')[1]
            return state[0]
        self.session(c.network,['tfo','1','y'],cmd)
        self.assertEqual(state,['1'])

    def test_refuse_default_mtu(self):
        def cmd(*args):
            if 'route' in args: return '[{"dev":"eth0"}]'
        with self.assertRaises(c.Refused):
            self.session(c.network,['mtu','eth0'],cmd)

    def test_mount(self):
        uid='12345678-1111-2222-3333-444444444444'
        part={'uuid':uid,'fstype':'ext4','path':'/dev/vdb1','maj:min':'8:17','type':'part','mountpoints':[None]}
        disk={'uuid':None,'fstype':None,'path':'/dev/vdb','maj:min':'8:16','type':'disk','mountpoints':[None],'children':[part]}
        root=dict(disk,children=[],path='/dev/vda',**{'maj:min':'8:0'})
        seen=[]
        def cmd(*args):
            seen.append(args)
            if args[0]=='lsblk': return json.dumps({'blockdevices':[root,disk]})
            if '--target' in args: return '8:0'
            if '--fstab' in args: return '/dev/vda /'
            if '--mountpoint' in args: return '8:17 ro,nosuid,nodev,noexec'
            if args[0]=='mount': return ''
            self.fail(args)
        with tempfile.TemporaryDirectory() as d, patch.object(c,'Path',return_value=Path(d)):
            self.session(c.mount_volume,[uid,'y'],cmd)
            self.assertEqual(sum(cmd[0]=='mount' for cmd in seen),1)
            part['mountpoints']=['/busy']
            with self.assertRaises(c.Refused): self.session(c.mount_volume,[uid],cmd)

if __name__=='__main__': unittest.main()
