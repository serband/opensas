/* Reproduce the engine references with invented WORK members.
   SAS OnDemand for Academics, 9.04.01M9P06052025. */
%put OSVERSION=&sysvlong4;
data work.ospro;
  input id x y time w;
  off=log(time);
  rid=_n_;
  datalines;
1 -1 1 1 1
1 0 4 1 2
2 -1 4 2 2
2 1 9 2 1
3 0 5 2 1
3 1 8 1 2
;
run;

/* CONVERGE controls fitting. CICONV controls the endpoints.
   95% profile limits for the slope were 0.16135757126824 and 1.11478766471296.
   Wald limits were 0.1444318019199 and 1.08913264807783. */
proc genmod data=work.ospro;
  model y=x / dist=poisson link=log offset=off lrci waldci converge=1e-10 ciconv=1e-10;
  ods output ParameterEstimates=work.osp14;
run;
data _null_;
  set work.osp14;
  put 'OSP14 ' parameter (_numeric_)(= best18.);
run;

data work.osnb;
  input x y @@;
  datalines;
-1 0 -1 1 -1 9 -1 2 0 0 0 2 0 14 0 4 1 1 1 2 1 19 1 6
;
run;
/* Without CICONV, the slope limits were -0.47247780392406 and 1.32941762035126.
   At 1e-10 they were -0.4724907925964 and 1.32943970487788.
   Dispersion limits were 0.40133048008293 and 3.01143106955375. */
proc genmod data=work.osnb;
  model y=x / dist=negbin link=log lrci converge=1e-10 ciconv=1e-10;
  ods output ParameterEstimates=work.osnb14;
run;
data _null_;
  set work.osnb14;
  put 'OSNB ' parameter (_numeric_)(= best18.);
run;

/* Weighted slope 0.62736009476558. Empirical SE for six independent
   subjects 0.13113449205447, for three pairs 0.16182522039485. */
%macro osgee(id,key);
  proc genmod data=work.ospro;
    class &key;
    model y=x / dist=poisson link=log offset=off;
    weight w;
    repeated subject=&key / type=ind ecovb;
    ods output GEEEmpPEst=work.osgp&id GEERCov=work.osgc&id;
  run;
  data _null_;
    set work.osgp&id;
    put "OSG&id " (_numeric_)(= best18.);
  run;
  data _null_;
    set work.osgc&id;
    put "OSC&id " (_numeric_)(best18. +1);
  run;
%mend;
%osgee(1,rid);
%osgee(2,id);

/* Ordinary fits 1 and 2 warn about complete and quasi-complete separation.
   Firth slope estimates for 1 through 3 were 6.08904365154803,
   3.41224766564505 and 3.69165399165109. */
%macro oslog(id,a,b);
  data work.oslog;
    n=10;
    x=0; y=&a; output;
    x=1; y=&b; output;
  run;
  proc logistic data=work.oslog;
    model y/n=x;
  run;
  proc logistic data=work.oslog;
    model y/n=x / firth covb gconv=1e-12;
    ods output ParameterEstimates=work.oslp CovB=work.oslc FitStatistics=work.oslf;
  run;
  data _null_;
    set work.oslp;
    put "OSL&id " variable estimate best18. '|' stderr best18.;
  run;
  data _null_;
    set work.oslc;
    put "OSV&id " (_numeric_)(best18. +1);
  run;
  data _null_;
    set work.oslf;
    put "OSF&id " criterion (_numeric_)(best18. +1);
  run;
%mend;
%oslog(1,0,10);
%oslog(2,0,6);
%oslog(3,1,9);

/* Mixed and pure groups with a finite maximum. Firth slope 3.76399839540906.
   Penalized -2 Log L was 173.052822146012, full 30.2747984700013. */
data work.osnear;
  input x y n @@;
  datalines;
0 1 10 1 0 100 2 50 100 3 100 100 4 9 10
;
run;
proc logistic data=work.osnear;
  model y/n=x / firth covb gconv=1e-12;
  ods output ParameterEstimates=work.osnp CovB=work.osnc FitStatistics=work.osnf;
run;
data _null_;
  set work.osnp;
  put 'OSL4 ' variable estimate best18. '|' stderr best18.;
run;
data _null_;
  set work.osnc;
  put 'OSV4 ' (_numeric_)(best18. +1);
run;
data _null_;
  set work.osnf;
  put 'OSF4 ' criterion (_numeric_)(best18. +1);
run;
