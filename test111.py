from pathlib import Path as P
src=P('Rust/RelocDeviceBridge/src/lib.rs').read_text()
s='from pathlib import Path as P\nsrc=P("Rust/RelocDeviceBridge/src/lib.rs").read_text()\nbody=src[src.index(\'            let mut count = 0;\'):src.index(\'        })\\n    });\\n    match result\',src.index(\'            let mut count = 0;\'))]\nP(\'../test109.rs\').write_text(\'\'\'\nuse std::{future::Future, time::Duration,task::{Context,Waker,Poll}};\nstruct Mock(String);\nimpl Mock {\n async fn clear(&mut self)->Result<(),String>{ self.0.push(\'C\');Ok(()) }\n async fn set(&mut self,_:f64,_:f64)->Result<(),String>{ self.0.push(\'S\');Ok(()) }\n}\nasync fn timeout<F:Future>(_:Duration,f:F)->Result<F::Output,()>{Ok(f.await)}\nasync fn sleep(_:Duration){}\nasync fn run(loc:&mut Mock,cmd:&[i32],seen:&mut Vec<u64>)->Result<(),String>{\n let context=();\n let mut next=cmd.iter();\n let mut point=|_:(),_:&mut f64,_:&mut f64,c:u64|{seen.push(c); *next.next().unwrap()};\n\'\'\'+body+\'\'\'\n}\nfn main(){\n for (commands,events,counts) in [(vec![0],"",vec![0]),(vec![250,0],"SC",vec![0,1]),(vec![250,250,-1,250,0],"SSCSC",vec![0,1,2,2,3]),(vec![250,250,-1,0],"SSC",vec![0,1,2,2])]{\n let mut mock=Mock(String::new());let mut seen=vec![];\n assert_eq!(Box::pin(run(&mut mock,&commands,&mut seen)).as_mut().poll(&mut Context::from_waker(Waker::noop())),Poll::Ready(Ok(())));\n assert_eq!(mock.0,events); assert_eq!(seen,counts);\n }\n println!("4 tests passed");\n}\n\'\'\')\n'.replace("src.index('        })\\n    });\\n    match result',","src.index('            }\\n            .await;\\n            if outcome',").replace('test109.rs','test111.rs')
exec(s)
x=src[src.index('#[derive(Default)]\nstruct Pool'):src.index('static STAGE:')]
y=src[src.index('            let (generation, saved)'):src.index('            let reused = saved.is_some()')]
z=src[src.index('            if outcome.is_ok()'):src.index('            outcome.map_err')]
P('../pool111.rs').write_text('''
use std::sync::{Mutex,OnceLock};
type Tunnel=(i32,i32,i32,i32);
struct StandIn;
fn runtime()->StandIn{StandIn}
impl StandIn {fn spawn_blocking(self,f:impl FnOnce()){f()}}
'''+x+'''
fn simulate(id:&str,ok:bool,disconnect:bool) -> bool {
 let identity=id.to_owned();
'''+y+'''
 let (control,adapter,rsd,port)=(1,2,3,4);
 let outcome=if ok{Ok(())}else{Err(())};
 if disconnect{rl_dvt_standby(false);rl_dvt_standby(true);}
'''+z+'''
 saved.is_some()
}
fn main(){
 assert!(!simulate("a",true,false));assert!(!rl_dvt_cached());
 rl_dvt_standby(true); assert!(!simulate("a",true,false));assert!(rl_dvt_cached());
 assert!(simulate("a",true,false));assert!(rl_dvt_cached());
 assert!(!simulate("b",true,false));assert!(rl_dvt_cached());
 assert!(simulate("b",false,false));assert!(!rl_dvt_cached());
 assert!(!simulate("b",true,true));assert!(!rl_dvt_cached());
 simulate("b",true,false);rl_dvt_standby(false);assert!(!rl_dvt_cached());
 println!("7 pool tests passed");
}
''')
