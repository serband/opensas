/* Reference input for stream_glm_tests.zig. SAS 9.4 M9.
   Run in SAS Studio. All tables are temporary and all data are synthetic. */
%put CHECK_VERSION=&sysvlong4;
data work.ocov_reg;
  input x y f w;
  datalines;
0 1 1 1
1 2.5 2 2
2 2 2 1
3 4.5 1 2
1.5 . 1 1
;
run;

proc reg data=work.ocov_reg plots=none;
  freq f;
  weight w;
  model y=x / covb clb alpha=.1;
  test intercept+x=1, x=0.5;
  output out=work.ocov_pr p=pred stdp=se lclm=ml uclm=mu lcl=pl ucl=pu;
quit;
data _null_;
  set work.ocov_pr;
  if x=1.5 then put 'CHECK_OLS ' pred=best16. se=best16. ml=best16. mu=best16. pl=best16. pu=best16.;
run;

data work.ocov_bin;
  input x y n;
  datalines;
0 10 30
1 20 30
;
run;
proc logistic data=work.ocov_bin;
  model y/n=x / covb clparm=wald converge=1e-12;
  test intercept=0, x=0;
  output out=work.ocov_pb p=pred stdxbeta=se lower=lo upper=hi;
run;
data _null_;
  set work.ocov_pb;
  put 'CHECK_BIN ' x= pred=best16. se=best16. lo=best16. hi=best16.;
run;
