/* SAS OnDemand 9.4 M9. All data, catalogs and the item store live in WORK. */
%put B20SYS=&sysvlong4;
%let os20opt=%sysfunc(getoption(fmtsearch,keyword));
proc format library=work.os20cat;
  value osband 1-<3='A' 3-<5='B' other='C';
run;
options fmtsearch=(work.os20cat);
data work.os20train;
  do g=1 to 4; do x=0,2; do e=-1,1;
    w=1+x;
    y=5+2*x+10*(g>=3)+e;
    output;
  end; end; end;
  g=1; x=10; w=4; y=.; output;
  format g osband.;
run;
data work.os20new;
  do g=1,2.5,3,4.5,7;
    x=1;
    output;
  end;
run;
proc glm data=work.os20train;
  class g;
  model y=g x / solution;
  weight w;
  lsmeans g;
  lsmeans g / at means;
  store out=work.os20fit;
run;
quit;

%macro os20score(id);
  proc plm restore=work.os20fit;
    score data=work.os20new out=work.os20sc&id predicted=p;
    lsmeans g;
    lsmeans g / at means;
    ods output lsmeans=work.os20ls&id;
  run;
  data _null_;
    set work.os20sc&id;
    format g;
    put "B20P&id " g= p=best18.;
  run;
  data _null_;
    set work.os20ls&id;
    put "B20L&id " (_all_)(=);
  run;
%mend;
%os20score(1)
options &os20opt;

proc format library=work.os20alt;
  value osband 1-<3='B' 3-<5='A' other='C';
run;
options fmtsearch=(work.os20alt);
data _null_;
  put 'B20ALT ';
  g=1;
  put g osband.;
run;
%os20score(2)
options fmtsearch=(work.formats);
%os20score(3)
options &os20opt;

/* CHARACTER range and width. C was absent from training. */
%let os20opt=%sysfunc(getoption(fmtsearch,keyword));
proc format library=work.os20char;
  value $district 'A'-<'D'='ABC group' 'D'='XYZ' other='XYZ other';
run;
options fmtsearch=(work.os20char);
data work.os20reg;
  length region $6;
  format region $district3.;
  input region $ y;
  datalines;
A 2
B 4
D 8
Z 10
;
run;
data work.os20regnew;
  length region $6;
  do region='A','B','C','D','Z'; output; end;
run;
proc glm data=work.os20reg;
  class region;
  model y=region;
  store out=work.os20regfit;
run;
quit;
options &os20opt;
proc plm restore=work.os20regfit;
  score data=work.os20regnew out=work.os20regsc predicted=p;
run;
data _null_;
  set work.os20regsc;
  format region;
  put 'B20P4 ' region= p=best18.;
run;
