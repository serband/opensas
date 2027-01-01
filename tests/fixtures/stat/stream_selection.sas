/* Synthetic engine references for B17-B19, SAS OnDemand 9.4 M9. */
%put OSVERSION=&sysvlong4;
data work.ossel;
  do x=-1,1; do z=-1,1; do r=1 to 4;
    y=10+.15*x+.02*z+3*x*z+(2*r-5)/10;
    events=10+6*x*z;
    n=20;
    output;
  end; end; end;
  z=.; y=999; output;
run;

%macro osstep(id,dir,h,extra);
  proc glmselect data=work.ossel plots=none;
    model y=x z x*z / hierarchy=&h &extra selection=&dir(select=sl stop=sl);
    ods output SelectionSummary=work.oss&id;
  run;
  data _null_; set work.oss&id; put "OSG&id " (_all_)(=); run;
%mend;
%osstep(1,forward,single,)
%osstep(2,forward,none,)
%osstep(3,backward,single,)
%osstep(4,backward,none,)
%osstep(5,forward,singleclass,%str(include=1))
%osstep(6,forward,single,%str(include=1))
proc glmselect data=work.ossel plots=none;
  model y=x z x*z / hierarchy=none selection=forward(select=sl steps=1);
run;

%macro oslogit(id,h,options);
  proc logistic data=work.ossel;
    model events/n=x z x*z / hierarchy=&h &options gconv=1e-12;
    ods output ParameterEstimates=work.osl&id;
  run;
  data _null_; set work.osl&id; put "OSL&id " variable estimate best18.; run;
%mend;
%oslogit(1,single,%str(selection=forward slentry=.05))
%oslogit(2,none,%str(selection=forward slentry=.05))
%oslogit(3,multiple,%str(selection=forward slentry=.05))
%oslogit(4,multiple,%str(selection=backward slstay=.05))

data work.osb17mix;
  set work.ossel;
  if z ne .;
run;
%macro osmix(id,cls,terms,h,extra);
  proc glmselect data=work.osb17mix plots=none;
    class &cls;
    model y=&terms / hierarchy=&h &extra selection=forward(select=sl stop=sl);
    ods output SelectionSummary=work.osm17&id;
  run;
  data _null_; set work.osm17&id; put "MIX&id " Step= EffectEntered=; run;
%mend;
%osmix(1,z,x z x*z,singleclass,)
%osmix(2,x,x z x*z,singleclass,)
%osmix(3,x z,x z x*z,singleclass,)
%osmix(4,z,x z x*z,singleclass,%str(include=1))
%osmix(5,z,z x x*z,singleclass,%str(include=1))
%osmix(6,z,x z x*z,none,%str(include=1))
%osmix(7,z,x z x*z,singleclass,%str(include=2))
%osmix(8,x,x z x*z,singleclass,%str(include=1))
%osmix(9,z,x z x*z,none,)

data work.ospart;
  do x=-1,1; do z=-1,1; do r=1 to 6;
    split=0; y=10+3*x+z+(2*r-5)/10;
    if r=5 then do; split=1; y=10+3*x-.5*z; end;
    if r=6 then do; split=2; y=50-x; end;
    output;
  end; end; end;
run;
%macro osval(id,method,choice);
  proc glmselect data=work.ospart plots=none;
    partition rolevar=split(train='0' validate='1' test='2');
    model y=x z / cvmethod=&method selection=forward(select=sl stop=none choose=&choice) stats=ase;
    ods output SelectionSummary=work.osv&id ParameterEstimates=work.osvp&id;
  run;
  data _null_; set work.osv&id; put "OSV&id " (_numeric_)(= best18.); run;
  data _null_; set work.osvp&id; put "OSB&id " parameter estimate best18.; run;
%mend;
%osval(1,split(4),validate)
%osval(2,index(r),cv)
%osval(3,split(4),cv)
%osval(4,block(4),cv)

data work.osb18uneven;
  do x=1 to 14;
    y=2*x+mod(x*x,7);
    output;
  end;
run;
proc glmselect data=work.osb18uneven plots=none;
  model y=x / cvmethod=block(4) selection=forward(select=sl stop=none choose=cv);
  ods output SelectionSummary=work.osv18;
run;
data _null_; set work.osv18; put "UNEVEN " (_numeric_)(= best18.); run;

data work.osdiff;
  set work.ospart;
  u=3+2*x;
  v=1+z+.5*x;
run;
%macro ospen(id,ds,terms,method,opt,strength);
  proc glmselect data=work.&ds plots=none;
    partition rolevar=split(train='0' validate='1' test='2');
    model y=&terms / selection=&method(stop=l1 l1choice=value l1=&strength &opt);
    ods output ParameterEstimates=work.osp&id;
  run;
  data _null_; set work.osp&id; put "OSP&id " parameter estimate best18.; run;
%mend;
%ospen(1,ospart,x z,lasso,,4)
%ospen(2,ospart,x z,elasticnet,%str(l2=.25),4)
%ospen(3,ospart,x z,lasso,,16)
%ospen(4,ospart,x z,elasticnet,%str(l2=1),4)
%ospen(5,osdiff,u v,lasso,,4)
%ospen(6,osdiff,u v,elasticnet,%str(l2=.25),4)
%ospen(7,osdiff,u v,lasso,,16)
%ospen(8,osdiff,u v,elasticnet,%str(l2=1),4)
