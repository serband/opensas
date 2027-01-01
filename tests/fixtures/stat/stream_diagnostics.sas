/* Synthetic SAS 9.4 M9 reference cases for model_diagnostics_tests.zig.
   All data and the fitted item store live in WORK. */
%put ODSVER=&sysvlong4;
data work.odfit;
  input x y f w;
  datalines;
0 1 1 1
1 2.5 2 2
2 2 2 1
3 4.5 1 2
1.5 . 1 1
;
run;
proc reg data=work.odfit plots=none;
  freq f;
  weight w;
  model y=x / influence;
  output out=work.odols p=pr r=r h=h student=st rstudent=rt press=pe
    cookd=cd dffits=df covratio=cv stdr=sr;
quit;
data _null_;
  set work.odols;
  put 'ODREG ' (x pr r h st rt pe cd df cv sr) (=best16.);
run;

data work.odcounts;
  input x y n;
  datalines;
0 1 10
0 3 10
1 4 10
1 8 10
;
run;
data work.odwc;
  set work.odcounts;
  f=1+mod(_n_,2);
  w=1+mod(_n_,3);
run;
proc logistic data=work.odwc;
  freq f;
  weight w;
  model y/n=x / converge=1e-12;
  output out=work.odwlog p=pr h=h reschi=rc resdev=rd c=c cbar=cb
    difchisq=dq difdev=dd dfbetas=d0 d1;
run;
data _null_;
  set work.odwlog;
  put 'ODBIN ' (x pr h rc rd c cb dq dd d0 d1) (=best16.);
run;
proc genmod data=work.odwc;
  freq f;
  weight w;
  model y=x / dist=poisson link=log scale=pearson;
  output out=work.odwpoi pred=pr h=h resraw=r reschi=rc resdev=rd
    stdreschi=sc stdresdev=sd cooksd=cd;
run;
data _null_;
  set work.odwpoi;
  put 'ODPOI ' (x pr h r rc rd sc sd cd) (=best16.);
run;
proc genmod data=work.odwc;
  freq f;
  weight w;
  model y/n=x / dist=binomial link=logit;
  output out=work.odgb pred=pr h=h resraw=r reschi=rc resdev=rd
    stdreschi=sc stdresdev=sd cooksd=cd;
run;
data _null_;
  set work.odgb;
  put 'ODGB ' (x pr h r rc rd sc sd cd) (=best16.);
run;

data work.odmore;
  input x y count;
  datalines;
-2 2 0
-1 4 4
0 3 3
1 7 7
2 9 9
;
run;
%macro odmodel(d,y,opts=);
proc genmod data=work.odmore;
  model &y=x / dist=&d &opts converge=1e-11;
  output out=work.odmoreout pred=pr h=h resraw=r reschi=rc resdev=rd
    stdreschi=sc stdresdev=sd cooksd=cd;
run;
data _null_;
  set work.odmoreout;
  if x in (-2,0,2) then put "ODM &d " (x pr h r rc rd sc sd cd) (=best16.);
run;
%mend;
%odmodel(normal,y,opts=link=identity scale=pearson)
%odmodel(gamma,y,opts=link=log scale=pearson)
%odmodel(igaussian,y,opts=link=log scale=pearson)
%odmodel(negbin,count,opts=link=log scale=0.5 noscale)

data work.odtrain;
  input x g $ y;
  datalines;
0 A 1
1 A 4
2 A 4
0 B 4
1 B 5
2 B 9
;
run;
proc glm data=work.odtrain plots=none;
  class g;
  model y=x g x*g;
  store work.odstore;
quit;
data work.odnew;
  input g $ x;
  datalines;
B 3
A 3
C 3
A .
;
run;
proc plm restore=work.odstore;
  score data=work.odnew out=work.odscored predicted=p stderr=se;
run;
data _null_;
  set work.odscored;
  put 'ODPLM ' g= x= p=best16. se=best16.;
run;
