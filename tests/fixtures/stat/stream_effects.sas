/* Synthetic SAS OnDemand 9.4 M9 references. Read the EFF lines in the log. */
%put EFFVER=&sysvlong4;
data work.oseff;
  input a b y;
  datalines;
0 0 1
0 0 3
0 0 2
0 1 5
0 1 7
1 0 4
1 0 6
1 1 9
1 1 11
1 1 13
1 1 15
;
run;
proc glm data=work.oseff;
  class a b;
  model y=a b a*b / ss1 ss2 ss3;
  lsmeans a b a*b / stderr cl pdiff;
  ods output ModelANOVA=work.osanova LSMeans=work.osls;
run;
quit;
data _null_; set work.osanova; put 'EFFA ' source= (_numeric_) (=best18.); run;
data _null_; set work.osls; put 'EFFM ' (_numeric_) (=best18.); run;

proc genmod data=work.oseff;
  class a b;
  model y=a b a*b / dist=poisson link=log type1 type3 wald;
  lsmeans a / ilink diff cl;
  ods output ModelANOVA=work.ost3 LSMeans=work.osgl Diffs=work.osgd;
run;
data _null_; set work.ost3; put 'EFFW ' source= (_numeric_) (=best18.); run;
data _null_; set work.osgl; put 'EFFG ' (_numeric_) (=best18.); run;
data _null_; set work.osgd; put 'EFFD ' (_numeric_) (=best18.); run;

data work.ossel;
  do x=1 to 24;
    z=mod(x,5);
    w=mod(7*x,11);
    y=2*x+3*z+mod(x,3);
    output;
  end;
run;
proc reg data=work.ossel;
  model y=x z w / selection=stepwise slentry=.05 slstay=.10;
  ods output SelectionSummary=work.ossteps;
run;
quit;
data _null_; set work.ossteps; put 'EFFS ' (_character_) (=) (_numeric_) (=best18.); run;

data work.osx;
  input x a y;
  datalines;
0 0 1
1 0 2
2 0 4
4 0 6
0 1 7
2 1 9
3 1 10
4 1 15
5 1 19
;
run;
proc glm data=work.osx;
  class a;
  model y=x a x*a / ss1 ss2 ss3;
  lsmeans a / stderr cl pdiff;
  lsmeans a / at x=3 stderr cl pdiff;
  ods output ModelANOVA=work.osxa LSMeans=work.osxm;
run;
quit;
data _null_; set work.osxa; put 'EFFX ' source= (_numeric_) (=best18.); run;
data _null_; set work.osxm; put 'EFFY ' (_numeric_) (=best18.); run;

proc glm data=work.ossel;
  model y=x x*x z / ss1 ss2 ss3;
  ods output ModelANOVA=work.ospa;
run;
quit;
data _null_; set work.ospa; put 'EFFP ' source= (_numeric_) (=best18.); run;
